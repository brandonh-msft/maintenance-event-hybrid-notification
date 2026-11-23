#requires -Version 7.4
BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..\infra\monitoring.bicep'
    $mainPath = Join-Path $PSScriptRoot '..\infra\main.bicep'
    $moduleOutput = Join-Path $TestDrive 'monitoring.json'
    $mainOutput = Join-Path $TestDrive 'main.json'
    az bicep build --file $modulePath --outfile $moduleOutput
    if ($LASTEXITCODE -ne 0) { throw 'Monitoring Bicep compilation failed.' }
    az bicep build --file $mainPath --outfile $mainOutput
    if ($LASTEXITCODE -ne 0) { throw 'Main Bicep compilation failed.' }
    $template = Get-Content -LiteralPath $moduleOutput -Raw | ConvertFrom-Json -AsHashtable
    $main = Get-Content -LiteralPath $mainOutput -Raw | ConvertFrom-Json -AsHashtable
}

Describe 'Central monitoring infrastructure' {
    It 'uses resource-specific names without a shared project prefix' {
        $workload = ($main.resources | Where-Object type -eq 'Microsoft.Resources/deployments').properties.template
        ($workload.resources | Where-Object type -eq 'Microsoft.EventGrid/topics').name | Should -Match "format\('topic-"
        ($workload.resources | Where-Object type -eq 'Microsoft.Automation/automationAccounts').name | Should -Match "format\('aa-"
        $workload.variables.workerName | Should -Match "format\('worker-"
        ($template.resources | Where-Object type -eq 'Microsoft.OperationalInsights/workspaces').name | Should -Match "format\('logs-"
        ($template.resources | Where-Object type -eq 'Microsoft.Portal/dashboards').name | Should -Match "format\('dashboard-"
    }

    It 'allows authenticated public queries while keeping ingestion private' {
        $workspace = $template.resources | Where-Object type -eq 'Microsoft.OperationalInsights/workspaces'
        $workspace.properties.retentionInDays | Should -Be 30
        $workspace.properties.publicNetworkAccessForIngestion | Should -Be 'Disabled'
        $workspace.properties.publicNetworkAccessForQuery | Should -Be 'Enabled'
        $scope = $template.resources | Where-Object type -eq 'Microsoft.Insights/privateLinkScopes/scopedResources'
        $scope.properties.linkedResourceId | Should -Match 'Microsoft\.OperationalInsights/workspaces'
        $endpoint = $template.resources | Where-Object type -eq 'Microsoft.Network/privateEndpoints'
        $endpoint.properties.privateLinkServiceConnections[0].properties.groupIds | Should -Contain 'azuremonitor'
        $template.variables.monitorZones.Count | Should -Be 4
        $dnsGroup = $template.resources | Where-Object type -eq 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups'
        $dnsGroup.properties.privateDnsZoneConfigs | Should -Match 'monitorDnsZoneConfigs'
        $dnsGroup.properties.privateDnsZoneConfigs | Should -Match 'privatelink\.blob'
    }

    It 'grants the azd principal read access only to the workspace and dashboard' {
        $assignments = @($template.resources | Where-Object type -eq 'Microsoft.Authorization/roleAssignments')
        $assignments.Count | Should -Be 2
        $workspaceRole = $assignments | Where-Object { $_.scope -match 'Microsoft\.OperationalInsights/workspaces' }
        $dashboardRole = $assignments | Where-Object { $_.scope -match 'Microsoft\.Portal/dashboards' }
        $workspaceRole.properties.roleDefinitionId | Should -Match '73c42c96-874c-492b-b04d-ab87d138a893'
        $dashboardRole.properties.roleDefinitionId | Should -Match 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
        $workspaceRole.properties.principalId | Should -Be "[parameters('deploymentPrincipalId')]"
        $dashboardRole.properties.principalId | Should -Be "[parameters('deploymentPrincipalId')]"
        $parameters = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\infra\main.parameters.json') -Raw | ConvertFrom-Json -AsHashtable
        $parameters.parameters.deploymentPrincipalId.value | Should -Be '${AZURE_PRINCIPAL_ID}'
        $workloadDeployment = $main.resources | Where-Object type -eq 'Microsoft.Resources/deployments'
        $workloadDeployment.properties.parameters.deploymentPrincipalId.value | Should -Be "[parameters('deploymentPrincipalId')]"
        $monitoringDeployment = $workloadDeployment.properties.template.resources | Where-Object {
            $_.type -eq 'Microsoft.Resources/deployments' -and $_.name -eq 'central-monitoring'
        }
        $monitoringDeployment.properties.parameters.deploymentPrincipalId.value | Should -Be "[parameters('deploymentPrincipalId')]"
    }

    It 'grants the deployment principal publisher access only to the Dev/Test topic' {
        $workload = ($main.resources | Where-Object type -eq 'Microsoft.Resources/deployments').properties.template
        $assignment = $workload.resources | Where-Object {
            $_.type -eq 'Microsoft.Authorization/roleAssignments' -and
            $_.properties.principalId -eq "[parameters('deploymentPrincipalId')]" -and
            $_.scope -match 'Microsoft\.EventGrid/topics'
        }
        @($assignment).Count | Should -Be 1
        $assignment.scope | Should -Match 'Microsoft\.EventGrid/topics'
        $assignment.properties.roleDefinitionId | Should -Match 'd5a91429-5739-47e2-a06b-3470a27159e7'
    }

    It 'grants the deployment principal job operator access on the Automation account' {
        $workload = ($main.resources | Where-Object type -eq 'Microsoft.Resources/deployments').properties.template
        $assignment = @($workload.resources | Where-Object {
            $_.type -eq 'Microsoft.Authorization/roleAssignments' -and
            $_.properties.principalId -eq "[parameters('deploymentPrincipalId')]" -and
            $_.scope -match 'Microsoft\.Automation/automationAccounts'
        })
        $assignment.Count | Should -Be 1
        $assignment[0].properties.roleDefinitionId | Should -Match '4fe576fe-1146-4730-92eb-48519fa6bf9f'
    }

    It 'allows public Dev/Test publishing with Entra authentication only' {
        $workload = ($main.resources | Where-Object type -eq 'Microsoft.Resources/deployments').properties.template
        $topic = $workload.resources | Where-Object type -eq 'Microsoft.EventGrid/topics'
        $topic.properties.publicNetworkAccess | Should -Be 'Enabled'
        $topic.properties.disableLocalAuth | Should -BeTrue
        ($workload.resources | Where-Object type -eq 'Microsoft.Storage/storageAccounts').properties.publicNetworkAccess | Should -Be 'Disabled'
        ($workload.resources | Where-Object type -eq 'Microsoft.Automation/automationAccounts').properties.publicNetworkAccess | Should -BeFalse
    }

    It 'exports the required logs and metrics from each workload resource' {
        $settings = @($template.resources | Where-Object type -eq 'Microsoft.Insights/diagnosticSettings')
        $settings.Count | Should -Be 7
        foreach ($expectation in @(
            @{ scope = 'Microsoft.EventGrid/topics'; categories = @('DataPlaneRequests', 'PublishFailures', 'DeliveryFailures') }
            @{ scope = 'Microsoft.EventGrid/systemTopics'; categories = @('DeliveryFailures') }
            @{ scope = 'Microsoft.Storage/storageAccounts/queueServices'; categories = @('StorageRead', 'StorageWrite', 'StorageDelete') }
            @{ scope = 'Microsoft.Storage/storageAccounts/blobServices'; categories = @('StorageRead', 'StorageWrite', 'StorageDelete') }
            @{ scope = 'Microsoft.Automation/automationAccounts'; categories = @('JobLogs', 'JobStreams') }
            @{ scope = 'Microsoft.Network/networkSecurityGroups'; categories = @('NetworkSecurityGroupEvent', 'NetworkSecurityGroupRuleCounter') }
        )) {
            $setting = $settings | Where-Object { $_.scope.Contains("'$($expectation.scope)'") }
            $setting | Should -Not -BeNullOrEmpty
            foreach ($category in $expectation.categories) {
                $setting.properties.logs.category | Should -Contain $category
            }
        }
        ($settings | Where-Object { $_.scope.Contains("'Microsoft.Compute/virtualMachines'") }).properties.metrics.category | Should -Contain 'AllMetrics'
    }

    It 'creates delivery and job alerts without notification actions' {
        $alerts = $template.resources | Where-Object type -eq 'Microsoft.Insights/metricAlerts'
        $alerts.Count | Should -Be 2
        $template.variables.eventGridAlerts.Count | Should -Be 6
        foreach ($namespace in @('Microsoft.EventGrid/topics', 'Microsoft.EventGrid/systemTopics')) {
            $metrics = @($template.variables.eventGridAlerts | Where-Object namespace -eq $namespace)
            $metrics.metric | Should -Contain 'DeliveryAttemptFailCount'
            $metrics.metric | Should -Contain 'DeadLetteredCount'
            $metrics.metric | Should -Contain 'DroppedEventCount'
        }
        foreach ($alert in $alerts) {
            $alert.properties.actions | Should -BeNullOrEmpty
            $alert.properties.enabled | Should -BeTrue
        }
        $jobAlert = $alerts | Where-Object { $_.name -match 'worker-job-failed' }
        $jobAlert.properties.criteria.allOf[0].metricName | Should -Be 'TotalJob'
        ($jobAlert.properties.criteria.allOf[0].dimensions | Where-Object name -eq 'Status').values | Should -Contain 'Failed'
        ($jobAlert.properties.criteria.allOf[0].dimensions | Where-Object name -eq 'Runbook').values | Should -Contain 'Receive-QueueMessage'
    }

    It 'ships resource-scoped log tiles and exposes both portal resource IDs' {
        $dashboard = $template.resources | Where-Object type -eq 'Microsoft.Portal/dashboards'
        $part = $dashboard.properties.lenses[0].copy[0].input.metadata
        $part.type | Should -Be 'Extension/Microsoft_OperationsManagementSuite_Workspace/PartType/LogsDashboardPart'
        $part.inputs | Should -Match 'Microsoft\.OperationalInsights/workspaces'
        $part.inputs | Should -Match 'FrameControlChart'
        $part.inputs | Should -Match 'AnalyticsGrid'
        $part.inputs | Should -Match 'timechart'
        $part.inputs | Should -Match 'Dimensions'
        $template.variables.dashboardTiles.Count | Should -Be 9
        foreach ($tile in $template.variables.dashboardTiles) {
            $tile.query | Should -Match '_ResourceId'
            $tile.query | Should -Match 'union isfuzzy=true'
        }
        $main.outputs.Keys | Should -Contain 'LOG_ANALYTICS_WORKSPACE_RESOURCE_ID'
        $main.outputs.Keys | Should -Contain 'DASHBOARD_RESOURCE_ID'
    }

    It 'graphs Event Grid metrics and failures, queue depth and activity, and worker pings' {
        $tiles = $template.variables.dashboardTiles
        foreach ($title in @('Event Grid failure logs', 'Event Grid delivery and dead letters',
            'Queue messages (account-wide, hourly or slower)', 'Queue message activity (successful requests)',
            'Hybrid Worker pings')) {
            $tile = $tiles | Where-Object title -eq $title
            $tile.chart | Should -BeTrue
            $tile.query | Should -Match 'TimeGenerated.*bin\(TimeGenerated,'
            $tile.query | Should -Match 'Value'
        }
        ($tiles | Where-Object title -eq 'Runbook job status').chart | Should -BeFalse
        $depth = $tiles | Where-Object title -eq 'Queue messages (account-wide, hourly or slower)'
        $depth.query | Should -Match 'QueueMessageCount'
        $depth.query | Should -Match 'avg\(Average\)'
        $activity = $tiles | Where-Object title -eq 'Queue message activity (successful requests)'
        $activity.splitSeries | Should -BeTrue
        $activity.query | Should -Match 'StorageQueueLogs'
        $activity.query | Should -Match 'PutMessage'
        $activity.query | Should -Match 'DeleteMessage'
        $activity.query | Should -Match '/events/messages'
        $activity.query | Should -Match 'StatusText == "Success"'
    }
}
