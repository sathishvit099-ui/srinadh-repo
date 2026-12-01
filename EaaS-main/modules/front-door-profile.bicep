// Front Door profile only. It runs before the web and function apps, which lock themselves to its Front Door ID.
// Matrix row: Front Door, part 1 of 2 (uat Standard, prod Premium); front-door.bicep adds the rest after the apps.

@description('The five mandatory tags.')
param tags object

@description('Profile name, afd-<app>-<env>.')
param name string

@description('Standard_AzureFrontDoor (uat) or Premium_AzureFrontDoor (prod: Private Link and managed WAF rules).')
param skuName string

@description('Resource ID of the app\'s Log Analytics workspace.')
param workspaceId string

resource profile 'Microsoft.Cdn/profiles@2026-07-01' = {
  name: name
  location: 'global'
  tags: tags
  sku: {
    name: skuName
  }
}

// allLogs holds the access, health probe and WAF logs.
#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: profile
  properties: {
    workspaceId: workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Name of the profile.')
output name string = profile.name

@description('Front Door ID (a GUID): origins admit only requests whose X-Azure-FDID header carries it.')
output frontDoorId string = profile.properties.frontDoorId
