targetScope = 'subscription'

@minLength(3)
@maxLength(40)
param environmentName string
param location string
@description('Object ID of the azd deployment principal.')
@minLength(1)
param deploymentPrincipalId string
@description('Public SSH key required by Linux provisioning. No inbound SSH is opened.')
param workerSshPublicKey string
@description('UTC start time for the recurring, unassigned guest-patch maintenance window.')
param maintenanceStartDateTime string

var tags = {
  'azd-env-name': environmentName
}

resource resourceGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-${environmentName}'
  location: location
  tags: tags
}

module resources 'resources.bicep' = {
  name: 'queue-worker'
  scope: resourceGroup
  params: {
    location: location
    tags: tags
    deploymentPrincipalId: deploymentPrincipalId
    workerSshPublicKey: workerSshPublicKey
    maintenanceStartDateTime: maintenanceStartDateTime
  }
}

output AZURE_RESOURCE_GROUP string = resourceGroup.name
output TOPIC_RESOURCE_ID string = resources.outputs.topicResourceId
output TOPIC_ENDPOINT string = resources.outputs.topicEndpoint
output STORAGE_ACCOUNT_NAME string = resources.outputs.storageAccountName
output STORAGE_ACCOUNT_RESOURCE_ID string = resources.outputs.storageAccountResourceId
output QUEUE_ENDPOINT string = resources.outputs.queueEndpoint
output DEADLETTER_CONTAINER_ENDPOINT string = resources.outputs.deadletterContainerEndpoint
output AUTOMATION_ACCOUNT_RESOURCE_ID string = resources.outputs.automationAccountResourceId
output WORKER_VM_RESOURCE_ID string = resources.outputs.workerVmResourceId
output WORKER_GROUP_NAME string = resources.outputs.workerGroupName
output MAINTENANCE_CONFIGURATION_RESOURCE_ID string = resources.outputs.maintenanceConfigurationResourceId
output MAINTENANCE_SYSTEM_TOPIC_RESOURCE_ID string = resources.outputs.maintenanceSystemTopicResourceId
output LOG_ANALYTICS_WORKSPACE_RESOURCE_ID string = resources.outputs.logAnalyticsWorkspaceResourceId
output DASHBOARD_RESOURCE_ID string = resources.outputs.dashboardResourceId
