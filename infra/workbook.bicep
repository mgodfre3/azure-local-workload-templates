@description('Stable, operator-selected GUID. Review any existing resource at this ID before deployment.')
param workbookId string
param displayName string
param location string
@description('Notebook/1.0 JSON generated offline by Export-WorkloadWorkbook.ps1.')
param serializedData string

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: workbookId
  location: location
  kind: 'shared'
  tags: {
    project: 'azure-local-workload-templates'
    function: 'WorkloadFleetWorkbook'
  }
  properties: {
    displayName: displayName
    category: 'workbook'
    sourceId: 'azure monitor'
    version: 'Notebook/1.0'
    serializedData: serializedData
    description: 'Declared multi-stamp workload membership and telemetry coverage; not continuous service availability.'
  }
}

output workbookResourceId string = workbook.id
