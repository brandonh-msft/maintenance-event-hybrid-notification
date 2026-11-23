#requires -Version 7.4
BeforeAll {
    $resourcesPath = Join-Path $PSScriptRoot '..\infra\resources.bicep'
    $resources = Get-Content -LiteralPath $resourcesPath -Raw
    $subscriptions = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\infra\event-subscriptions.bicep') -Raw
}

Describe 'Maintenance event queue wiring' {
    It 'defines an unassigned InGuestPatch configuration with a recurring window' {
        $resources | Should -Match "(?s)resource maintenanceConfiguration .*?maintenanceScope: 'InGuestPatch'.*?duration: '04:00'.*?recurEvery: 'Week Sunday'"
        $resources | Should -Not -Match 'maintenanceAssignments'
    }

    It 'filters the maintenance system topic to pre-maintenance and delivers to the existing queue and dead-letter container with identity' {
        $resources | Should -Match "(?s)resource maintenanceSystemTopic .*?identity: \{\s*type: 'SystemAssigned'.*?source: maintenanceConfiguration\.id.*?topicType: 'Microsoft\.Maintenance\.MaintenanceConfigurations'"
        $subscriptions | Should -Match "(?s)resource maintenanceEventSubscription .*?parent: systemTopic.*?'Microsoft\.Maintenance\.PreMaintenanceEvent'"
        $subscriptions | Should -Match "(?s)endpointType: 'StorageQueue'.*?queueName: 'events'"
        $subscriptions | Should -Match "(?s)endpointType: 'StorageBlob'.*?blobContainerName: 'deadletter'"
        ([regex]::Matches($subscriptions, "type: 'SystemAssigned'")).Count | Should -Be 2
    }
}
