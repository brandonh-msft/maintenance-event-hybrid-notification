param location string = resourceGroup().location
param tags object = {}
param deploymentPrincipalId string
@minLength(1)
param workerSshPublicKey string
param maintenanceStartDateTime string
param workerAdminUsername string = 'queueworker'

var unique = uniqueString(subscription().id, resourceGroup().id)
var workerName = 'worker-${unique}'
var workerGroupName = 'queue-workers'
var privateServices = [
  {
    name: 'queue'
    resourceId: storage.id
    groupId: 'queue'
    zone: 'privatelink.queue.${environment().suffixes.storage}'
  }
  {
    name: 'blob'
    resourceId: storage.id
    groupId: 'blob'
    zone: 'privatelink.blob.${environment().suffixes.storage}'
  }
  {
    name: 'topic'
    resourceId: topic.id
    groupId: 'topic'
    zone: 'privatelink.eventgrid.azure.net'
  }
  {
    name: 'automation'
    resourceId: automation.id
    groupId: 'DSCAndHybridWorker'
    zone: 'privatelink.azure-automation.net'
  }
]

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: 'st${unique}'
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      // Event Grid push delivery/dead lettering cannot traverse Private Link.
      bypass: 'AzureServices'
      defaultAction: 'Deny'
    }
  }
}

resource queueService 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource queue 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' = {
  parent: queueService
  name: 'events'
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource deadletter 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: 'deadletter'
  properties: {
    publicAccess: 'None'
  }
}

resource topic 'Microsoft.EventGrid/topics@2025-02-15' = {
  name: 'topic-${unique}'
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    inputSchema: 'EventGridSchema'
    publicNetworkAccess: 'Enabled'
    disableLocalAuth: true
    minimumTlsVersionAllowed: '1.2'
  }
}

resource sender 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, topic.id, 'queue-sender')
  scope: storage
  properties: {
    principalId: topic.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'c6a89b2d-59bc-44d0-9896-0f6e12d7b80a')
  }
}

resource deadletterWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, topic.id, 'deadletter-writer')
  scope: storage
  properties: {
    principalId: topic.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
  }
}

resource maintenanceConfiguration 'Microsoft.Maintenance/maintenanceConfigurations@2023-04-01' = {
  name: 'maintenance-${unique}'
  location: location
  tags: tags
  properties: {
    maintenanceScope: 'InGuestPatch'
    namespace: 'Microsoft.Maintenance'
    visibility: 'Custom'
    extensionProperties: {
      InGuestPatchMode: 'User'
    }
    installPatches: {
      linuxParameters: {
        classificationsToInclude: [
          'Critical'
          'Security'
        ]
      }
      windowsParameters: {
        classificationsToInclude: [
          'Critical'
          'Security'
        ]
      }
      rebootSetting: 'IfRequired'
    }
    maintenanceWindow: {
      duration: '04:00'
      recurEvery: 'Week Sunday'
      startDateTime: maintenanceStartDateTime
      timeZone: 'UTC'
    }
  }
}

resource maintenanceSystemTopic 'Microsoft.EventGrid/systemTopics@2025-02-15' = {
  name: 'maintenance-topic-${unique}'
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    source: maintenanceConfiguration.id
    topicType: 'Microsoft.Maintenance.MaintenanceConfigurations'
  }
}

resource maintenanceQueueSender 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, maintenanceSystemTopic.id, 'maintenance-queue-sender')
  scope: storage
  properties: {
    principalId: maintenanceSystemTopic.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'c6a89b2d-59bc-44d0-9896-0f6e12d7b80a')
  }
}

resource maintenanceDeadletterWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, maintenanceSystemTopic.id, 'maintenance-deadletter-writer')
  scope: storage
  properties: {
    principalId: maintenanceSystemTopic.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
  }
}

resource egressIp 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: 'egress-${unique}'
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

resource nat 'Microsoft.Network/natGateways@2023-11-01' = {
  name: 'nat-${unique}'
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIpAddresses: [
      { id: egressIp.id }
    ]
  }
}

resource workerNsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: '${workerName}-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'DenyAllInbound'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourcePortRange: '*'
          destinationPortRange: '*'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: 'vnet-${unique}'
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.30.0.0/16'
      ]
    }
    subnets: [
      {
        name: 'workers'
        properties: {
          addressPrefix: '10.30.0.0/24'
          defaultOutboundAccess: false
          natGateway: { id: nat.id }
          networkSecurityGroup: { id: workerNsg.id }
        }
      }
      {
        name: 'private-endpoints'
        properties: {
          addressPrefix: '10.30.1.0/24'
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

resource automation 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: 'aa-${unique}'
  location: location
  tags: tags
  properties: {
    publicNetworkAccess: false
    sku: {
      name: 'Basic'
    }
  }
}

resource deploymentJobOperator 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(automation.id, deploymentPrincipalId, '4fe576fe-1146-4730-92eb-48519fa6bf9f')
  scope: automation
  properties: {
    principalId: deploymentPrincipalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4fe576fe-1146-4730-92eb-48519fa6bf9f')
  }
}

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [
  for service in privateServices: {
    name: service.zone
    location: 'global'
    tags: tags
  }
]

resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [
  for (service, index) in privateServices: {
    parent: zones[index]
    name: 'workload'
    location: 'global'
    properties: {
      registrationEnabled: false
      virtualNetwork: { id: vnet.id }
    }
  }
]

resource privateEndpoints 'Microsoft.Network/privateEndpoints@2023-11-01' = [
  for service in privateServices: {
    name: 'pe-${service.name}-${unique}'
    location: location
    tags: tags
    properties: {
      subnet: { id: vnet.properties.subnets[1].id }
      privateLinkServiceConnections: [
        {
          name: service.name
          properties: {
            privateLinkServiceId: service.resourceId
            groupIds: [service.groupId]
          }
        }
      ]
    }
  }
]

resource dnsGroups 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = [
  for (service, index) in privateServices: {
    parent: privateEndpoints[index]
    name: 'default'
    properties: {
      privateDnsZoneConfigs: [
        {
          name: service.name
          properties: { privateDnsZoneId: zones[index].id }
        }
      ]
    }
  }
]

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: '${workerName}-nic'
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'private'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: vnet.properties.subnets[0].id }
        }
      }
    ]
  }
}

resource worker 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: workerName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    hardwareProfile: { vmSize: 'Standard_B2s' }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: '0001-com-ubuntu-server-jammy'
        sku: '22_04-lts-gen2'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'StandardSSD_LRS' }
      }
    }
    osProfile: {
      computerName: workerName
      adminUsername: workerAdminUsername
      linuxConfiguration: {
        disablePasswordAuthentication: true
        provisionVMAgent: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${workerAdminUsername}/.ssh/authorized_keys'
              keyData: workerSshPublicKey
            }
          ]
        }
      }
    }
    networkProfile: {
      networkInterfaces: [{ id: nic.id }]
    }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
  }
}

resource bootstrap 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: worker
  name: 'InstallPowerShell'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.Extensions'
    type: 'CustomScript'
    typeHandlerVersion: '2.1'
    autoUpgradeMinorVersion: true
    settings: {
      script: base64('${loadTextContent('worker-bootstrap.sh')}\n${replace(loadTextContent('wait-automation-private-link.sh'), '__AUTOMATION_SERVICE_HOST__', split(replace(automation.properties.automationHybridServiceUrl, 'https://', ''), '/')[0])}')
    }
  }
  dependsOn: [
    dnsGroups
    links
  ]
}

resource processor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(queue.id, worker.id, 'queue-processor')
  scope: queue
  properties: {
    principalId: worker.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '8a0f0c08-91a1-4084-bc3d-661d67233fed')
  }
}

resource publisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(topic.id, worker.id, 'topic-publisher')
  scope: topic
  properties: {
    principalId: worker.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'd5a91429-5739-47e2-a06b-3470a27159e7')
  }
}

resource deploymentPublisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(topic.id, deploymentPrincipalId, 'd5a91429-5739-47e2-a06b-3470a27159e7')
  scope: topic
  properties: {
    principalId: deploymentPrincipalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'd5a91429-5739-47e2-a06b-3470a27159e7')
  }
}

module monitoring 'monitoring.bicep' = {
  name: 'central-monitoring'
  params: {
    location: location
    tags: tags
    deploymentPrincipalId: deploymentPrincipalId
    virtualNetworkName: vnet.name
    workerName: worker.name
    automationName: automation.name
    storageName: storage.name
    topicName: topic.name
    maintenanceTopicName: maintenanceSystemTopic.name
    nsgName: workerNsg.name
  }
  dependsOn: [
    queueService
    blobService
    zones
    links
  ]
}

output topicResourceId string = topic.id
output topicEndpoint string = topic.properties.endpoint
output storageAccountName string = storage.name
output storageAccountResourceId string = storage.id
output queueEndpoint string = '${storage.properties.primaryEndpoints.queue}${queue.name}'
output deadletterContainerEndpoint string = '${storage.properties.primaryEndpoints.blob}${deadletter.name}'
output automationAccountResourceId string = automation.id
output workerVmResourceId string = worker.id
output workerGroupName string = workerGroupName
output maintenanceConfigurationResourceId string = maintenanceConfiguration.id
output maintenanceSystemTopicResourceId string = maintenanceSystemTopic.id
output logAnalyticsWorkspaceResourceId string = monitoring.outputs.workspaceResourceId
output dashboardResourceId string = monitoring.outputs.dashboardResourceId
