param topicName string
param maintenanceTopicName string
param storageName string

resource topic 'Microsoft.EventGrid/topics@2025-02-15' existing = {
  name: topicName
}
resource systemTopic 'Microsoft.EventGrid/systemTopics@2025-02-15' existing = {
  name: maintenanceTopicName
}
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageName
}

var destinationProperties = {
  deliveryWithResourceIdentity: {
    identity: { type: 'SystemAssigned' }
    destination: {
      endpointType: 'StorageQueue'
      properties: {
        resourceId: storage.id
        queueName: 'events'
        queueMessageTimeToLiveInSeconds: 86400
      }
    }
  }
  deadLetterWithResourceIdentity: {
    identity: { type: 'SystemAssigned' }
    deadLetterDestination: {
      endpointType: 'StorageBlob'
      properties: {
        resourceId: storage.id
        blobContainerName: 'deadletter'
      }
    }
  }
  eventDeliverySchema: 'EventGridSchema'
  retryPolicy: {
    maxDeliveryAttempts: 30
    eventTimeToLiveInMinutes: 1440
  }
}

resource queueSubscription 'Microsoft.EventGrid/eventSubscriptions@2025-02-15' = {
  name: 'queue-worker'
  scope: topic
  properties: destinationProperties
}
resource maintenanceEventSubscription 'Microsoft.EventGrid/systemTopics/eventSubscriptions@2025-02-15' = {
  parent: systemTopic
  name: 'maintenance-premaintenance'
  properties: union(destinationProperties, {
    filter: {
      includedEventTypes: ['Microsoft.Maintenance.PreMaintenanceEvent']
    }
  })
}
