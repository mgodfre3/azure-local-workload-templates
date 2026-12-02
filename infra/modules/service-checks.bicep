targetScope = 'resourceGroup'

param location string
param probeName string
param workspaceResourceId string
param ruleName string
param tags object = {}

resource probe 'Microsoft.HybridCompute/machines@2024-07-10' existing = {
  name: probeName
}

// Separate opt-in route: never replace inherited or workload collection rules.
resource collection 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: ruleName
  location: location
  kind: 'Windows'
  tags: tags
  properties: {
    dataSources: {
      windowsEventLogs: [
        {
          name: 'peerServiceResults'
          streams: ['Microsoft-Event']
          xPathQueries: [
            'Application!*[System[Provider[@Name="AzureLocal.WorkloadChecks"] and EventID=42001 and Level=4]]'
          ]
        }
      ]
    }
    destinations: {
      logAnalytics: [
        {
          name: 'serviceResults'
          workspaceResourceId: workspaceResourceId
        }
      ]
    }
    dataFlows: [
      {
        streams: ['Microsoft-Event']
        destinations: ['serviceResults']
      }
    ]
  }
}

resource association 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = {
  name: 'workload-service-checks'
  scope: probe
  properties: {
    dataCollectionRuleId: collection.id
  }
}
