param location string
param tags object
@description('Object ID of the azd deployment principal.')
param deploymentPrincipalId string
param virtualNetworkName string
param workerName string
param automationName string
param storageName string
param topicName string
param maintenanceTopicName string
param nsgName string

var suffix = uniqueString(subscription().id, resourceGroup().id)
var monitorZones = [
  'privatelink.monitor.azure.com'
  'privatelink.oms.opinsights.azure.com'
  'privatelink.ods.opinsights.azure.com'
  'privatelink.agentsvc.azure-automation.net'
]
var monitorDnsZoneConfigs = [for (zone, index) in monitorZones: {
  name: 'monitor-${index}'
  properties: { privateDnsZoneId: zones[index].id }
}]

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' existing = {
  name: virtualNetworkName
}
resource blobZone 'Microsoft.Network/privateDnsZones@2020-06-01' existing = {
  name: 'privatelink.blob.${environment().suffixes.storage}'
}
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageName
}
resource queueService 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' existing = {
  parent: storage
  name: 'default'
}
resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  parent: storage
  name: 'default'
}
resource topic 'Microsoft.EventGrid/topics@2025-02-15' existing = {
  name: topicName
}
resource systemTopic 'Microsoft.EventGrid/systemTopics@2025-02-15' existing = {
  name: maintenanceTopicName
}
resource automation 'Microsoft.Automation/automationAccounts@2023-11-01' existing = {
  name: automationName
}
resource worker 'Microsoft.Compute/virtualMachines@2024-07-01' existing = {
  name: workerName
}
resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' existing = {
  name: nsgName
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'logs-${suffix}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    publicNetworkAccessForIngestion: 'Disabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

resource monitorScope 'Microsoft.Insights/privateLinkScopes@2021-09-01' = {
  name: 'monitor-${suffix}'
  location: 'global'
  tags: tags
  properties: {
    accessModeSettings: {
      ingestionAccessMode: 'Open'
      queryAccessMode: 'Open'
    }
  }
}
resource scopedWorkspace 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-09-01' = {
  parent: monitorScope
  name: 'workspace'
  properties: { linkedResourceId: workspace.id }
}
resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for zone in monitorZones: {
  name: zone
  location: 'global'
  tags: tags
}]
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for (zone, index) in monitorZones: {
  parent: zones[index]
  name: 'workload'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: { id: vnet.id }
  }
}]
resource monitorEndpoint 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: 'pe-monitor-${suffix}'
  location: location
  tags: tags
  properties: {
    subnet: { id: vnet.properties.subnets[1].id }
    privateLinkServiceConnections: [
      {
        name: 'azuremonitor'
        properties: {
          privateLinkServiceId: monitorScope.id
          groupIds: ['azuremonitor']
        }
      }
    ]
  }
  dependsOn: [scopedWorkspace]
}
resource monitorDnsGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = {
  parent: monitorEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: concat(monitorDnsZoneConfigs, [
      { name: 'blob', properties: { privateDnsZoneId: blobZone.id } }
    ])
  }
}

resource topicDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: topic
  properties: {
    workspaceId: workspace.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [
      { category: 'DataPlaneRequests', enabled: true }
      { category: 'PublishFailures', enabled: true }
      { category: 'DeliveryFailures', enabled: true }
    ]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource systemTopicDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: systemTopic
  properties: {
    workspaceId: workspace.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [{ category: 'DeliveryFailures', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource queueDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: queueService
  properties: {
    workspaceId: workspace.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [
      { category: 'StorageRead', enabled: true }
      { category: 'StorageWrite', enabled: true }
      { category: 'StorageDelete', enabled: true }
    ]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource blobDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: blobService
  properties: {
    workspaceId: workspace.id
    logAnalyticsDestinationType: 'Dedicated'
    logs: [
      { category: 'StorageRead', enabled: true }
      { category: 'StorageWrite', enabled: true }
      { category: 'StorageDelete', enabled: true }
    ]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource automationDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: automation
  properties: {
    workspaceId: workspace.id
    logs: [
      { category: 'JobLogs', enabled: true }
      { category: 'JobStreams', enabled: true }
    ]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource workerDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: worker
  properties: {
    workspaceId: workspace.id
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}
resource nsgDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'central-monitoring'
  scope: nsg
  properties: {
    workspaceId: workspace.id
    logs: [
      { category: 'NetworkSecurityGroupEvent', enabled: true }
      { category: 'NetworkSecurityGroupRuleCounter', enabled: true }
    ]
  }
}

var eventGridAlerts = [
  { label: 'devtest-delivery-failed', resourceId: topic.id, namespace: 'Microsoft.EventGrid/topics', metric: 'DeliveryAttemptFailCount' }
  { label: 'devtest-deadlettered', resourceId: topic.id, namespace: 'Microsoft.EventGrid/topics', metric: 'DeadLetteredCount' }
  { label: 'devtest-dropped', resourceId: topic.id, namespace: 'Microsoft.EventGrid/topics', metric: 'DroppedEventCount' }
  { label: 'maintenance-delivery-failed', resourceId: systemTopic.id, namespace: 'Microsoft.EventGrid/systemTopics', metric: 'DeliveryAttemptFailCount' }
  { label: 'maintenance-deadlettered', resourceId: systemTopic.id, namespace: 'Microsoft.EventGrid/systemTopics', metric: 'DeadLetteredCount' }
  { label: 'maintenance-dropped', resourceId: systemTopic.id, namespace: 'Microsoft.EventGrid/systemTopics', metric: 'DroppedEventCount' }
]
resource eventAlerts 'Microsoft.Insights/metricAlerts@2018-03-01' = [for alert in eventGridAlerts: {
  name: 'alert-${alert.label}-${suffix}'
  location: 'global'
  tags: tags
  properties: {
    description: 'Event Grid ${alert.metric} is greater than zero.'
    severity: 2
    enabled: true
    scopes: [alert.resourceId]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [{
        name: 'threshold'
        criterionType: 'StaticThresholdCriterion'
        metricNamespace: alert.namespace
        metricName: alert.metric
        operator: 'GreaterThan'
        threshold: 0
        timeAggregation: 'Total'
      }]
    }
  }
}]
resource jobAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-worker-job-failed-${suffix}'
  location: 'global'
  tags: tags
  properties: {
    description: 'A queue receiver runbook job failed or was suspended.'
    severity: 2
    enabled: true
    scopes: [automation.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [{
        name: 'failed-jobs'
        criterionType: 'StaticThresholdCriterion'
        metricNamespace: 'Microsoft.Automation/automationAccounts'
        metricName: 'TotalJob'
        dimensions: [
          { name: 'Runbook', operator: 'Include', values: ['Receive-QueueMessage'] }
          { name: 'Status', operator: 'Include', values: ['Failed', 'Suspended'] }
        ]
        operator: 'GreaterThan'
        threshold: 0
        timeAggregation: 'Total'
      }]
    }
  }
}

var dashboardTiles = [
  {
    title: 'Runbook job status'
    chart: false
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, Category:string)[]), AzureDiagnostics | where _ResourceId =~ "${automation.id}" and Category == "JobLogs" | project TimeGenerated, Runbook = column_ifexists("RunbookName_s", ""), Status = column_ifexists("ResultType", ""), Job = tostring(column_ifexists("JobId_g", "")) | order by TimeGenerated desc | take 50'
  }
  {
    title: 'Runbook output and errors'
    chart: false
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, Category:string)[]), AzureDiagnostics | where _ResourceId =~ "${automation.id}" and Category == "JobStreams" | project TimeGenerated, Stream = column_ifexists("StreamType_s", ""), Message = column_ifexists("ResultDescription", "") | order by TimeGenerated desc | take 50'
  }
  {
    title: 'Event Grid failure logs'
    chart: true
    splitSeries: true
    query: 'union isfuzzy=true withsource=Series (datatable(TimeGenerated:datetime, _ResourceId:string)[]), AegDeliveryFailureLogs, AegPublishFailureLogs | where _ResourceId in~ ("${topic.id}", "${systemTopic.id}") | summarize Value = todouble(count()) by TimeGenerated = bin(TimeGenerated, 5m), Series | order by TimeGenerated asc'
  }
  {
    title: 'Event Grid delivery and dead letters'
    chart: true
    splitSeries: true
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, MetricName:string, Total:real)[]), AzureMetrics | where _ResourceId in~ ("${topic.id}", "${systemTopic.id}") and MetricName in ("DeliverySuccessCount", "DeadLetteredCount", "DroppedEventCount", "Delivered Events", "Dead Lettered Events", "Dropped Events") | summarize Value = sum(Total) by TimeGenerated = bin(TimeGenerated, 5m), _ResourceId, MetricName | extend Series = strcat(tostring(split(_ResourceId, "/")[-1]), " / ", MetricName) | project TimeGenerated, Value, Series | order by TimeGenerated asc'
  }
  {
    title: 'Queue and blob transactions'
    chart: false
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, OperationName:string, StatusText:string)[]), StorageQueueLogs, StorageBlobLogs | where _ResourceId in~ ("${storage.id}", "${queueService.id}", "${blobService.id}") | summarize Requests = count() by _ResourceId, OperationName, StatusText | order by Requests desc | take 50'
  }
  {
    title: 'Worker platform metrics'
    chart: false
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, MetricName:string, Average:real)[]), AzureMetrics | where _ResourceId =~ "${worker.id}" and MetricName in ("Percentage CPU", "VmAvailabilityMetric", "VM Availability Metric") | summarize Average = avg(Average), Latest = max(TimeGenerated) by MetricName'
  }
  {
    title: 'Queue messages (account-wide, hourly or slower)'
    chart: true
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, MetricName:string, Average:real)[]), AzureMetrics | where _ResourceId in~ ("${storage.id}", "${queueService.id}") and MetricName in ("QueueMessageCount", "Queue Message Count") | summarize Value = avg(Average) by TimeGenerated = bin(TimeGenerated, 1h) | order by TimeGenerated asc'
  }
  {
    title: 'Queue message activity (successful requests)'
    chart: true
    splitSeries: true
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, OperationName:string, StatusText:string, Uri:string)[]), StorageQueueLogs | where _ResourceId =~ "${queueService.id}" and OperationName in ("PutMessage", "DeleteMessage") and StatusText == "Success" | extend Path = tostring(parse_url(Uri).Path) | where Path == "/events/messages" or Path startswith "/events/messages/" | summarize Value = todouble(count()) by TimeGenerated = bin(TimeGenerated, 5m), Series = OperationName | order by TimeGenerated asc'
  }
  {
    title: 'Hybrid Worker pings'
    chart: true
    splitSeries: false
    query: 'union isfuzzy=true (datatable(TimeGenerated:datetime, _ResourceId:string, MetricName:string, Total:real)[]), AzureMetrics | where _ResourceId =~ "${automation.id}" and MetricName in ("HybridWorkerPing", "Hybrid Worker Ping") | summarize Value = sum(Total) by TimeGenerated = bin(TimeGenerated, 5m) | order by TimeGenerated asc'
  }
]
resource dashboard 'Microsoft.Portal/dashboards@2022-12-01-preview' = {
  name: 'dashboard-${suffix}'
  location: location
  tags: union(tags, { 'hidden-title': 'Maintenance queue monitoring' })
  properties: {
    lenses: [{
      order: 0
      parts: [for (tile, index) in dashboardTiles: {
        position: {
          x: (index % 2) * 6
          y: (index / 2) * 4
          colSpan: 6
          rowSpan: 4
        }
        metadata: {
          #disable-next-line BCP036 // The dashboard schema currently models only Markdown tiles.
          type: 'Extension/Microsoft_OperationsManagementSuite_Workspace/PartType/LogsDashboardPart'
          inputs: concat([
            { name: 'Scope', value: { resourceIds: [workspace.id] }, isOptional: true }
            { name: 'Version', value: '2.0', isOptional: true }
            { name: 'TimeRange', value: 'P1D', isOptional: true }
            { name: 'Query', value: tile.query, isOptional: true }
            { name: 'ControlType', value: tile.chart ? 'FrameControlChart' : 'AnalyticsGrid', isOptional: true }
            { name: 'PartTitle', value: tile.title, isOptional: true }
            { name: 'IsQueryContainTimeRange', value: false, isOptional: true }
          ], tile.chart ? [
            { name: 'SpecificChart', value: 'timechart', isOptional: true }
            {
              name: 'Dimensions'
              value: {
                xAxis: { name: 'TimeGenerated', type: 'datetime' }
                yAxis: [{ name: 'Value', type: 'real' }]
                splitBy: tile.splitSeries ? [{ name: 'Series', type: 'string' }] : []
                aggregation: 'Sum'
              }
              isOptional: true
            }
            { name: 'LegendOptions', value: { isEnabled: tile.splitSeries, position: 'Bottom' }, isOptional: true }
          ] : [])
          #disable-next-line BCP037 // Log tiles use a different content schema from Markdown tiles.
          settings: { content: { PartTitle: tile.title, IsQueryContainTimeRange: false } }
        }
      }]
    }]
  }
}

resource workspaceViewer 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(workspace.id, deploymentPrincipalId, '73c42c96-874c-492b-b04d-ab87d138a893')
  scope: workspace
  properties: {
    principalId: deploymentPrincipalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893')
  }
}
resource dashboardViewer 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(dashboard.id, deploymentPrincipalId, 'acdd72a7-3385-48ef-bd42-f606fba81ae7')
  scope: dashboard
  properties: {
    principalId: deploymentPrincipalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'acdd72a7-3385-48ef-bd42-f606fba81ae7')
  }
}

output workspaceResourceId string = workspace.id
output dashboardResourceId string = dashboard.id
