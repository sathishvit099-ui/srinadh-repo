// Data Factory with a managed VNet whose AutoResolve runtime reaches the Data Lake through managed private endpoints.
// Matrix row: Azure Data Factory (prod). Pipelines, linked services and Git integration are the data team's content.

import { commonType, networkType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('private (prod): public network access off and private endpoints dataFactory and portal.')
param network networkType

@description('Factory name, adf-<app>-<env>-<id> (globally unique).')
param name string

@description('Name of the Data Lake storage account in this resource group. It must exist before this module runs.')
param dataLakeName string

var roles = loadJsonContent('roles.json').roles

// Managed private endpoints to the lake. Azure creates each one Pending; the deploy script approves it on the lake.
var lakeEndpoints = [
  { name: 'mpe-dls-blob', groupId: 'blob' }
  { name: 'mpe-dls-dfs', groupId: 'dfs' }
]

var privateEndpoints = network.private
  ? [
      { groupId: 'dataFactory', zone: 'datafactory' }
      { groupId: 'portal', zone: 'adfportal' }
    ]
  : []

resource factory 'Microsoft.DataFactory/factories@2018-06-01' = {
  name: name
  location: common.location
  tags: common.tags
  identity: { type: 'SystemAssigned' }
  properties: {
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
  }
}

// The managed VNet, its runtime and its endpoints take no tags.
resource managedVnet 'Microsoft.DataFactory/factories/managedVirtualNetworks@2018-06-01' = {
  parent: factory
  name: 'default'
  properties: {}
}

resource runtime 'Microsoft.DataFactory/factories/integrationRuntimes@2018-06-01' = {
  parent: factory
  name: 'AutoResolveIntegrationRuntime'
  properties: {
    type: 'Managed'
    managedVirtualNetwork: { referenceName: managedVnet.name, type: 'ManagedVirtualNetworkReference' }
    typeProperties: { computeProperties: { location: 'AutoResolve' } }
  }
}

resource lake 'Microsoft.Storage/storageAccounts@2026-04-01' existing = {
  name: dataLakeName
}

// One at a time and after the runtime: each one is a change to the same managed VNet.
@batchSize(1)
resource lakeEndpoint 'Microsoft.DataFactory/factories/managedVirtualNetworks/managedPrivateEndpoints@2018-06-01' = [
  for endpoint in lakeEndpoints: {
    parent: managedVnet
    name: endpoint.name
    dependsOn: [runtime]
    properties: {
      privateLinkResourceId: lake.id
      groupId: endpoint.groupId
    }
  }
]

// The factory's own identity reads and writes lake data (the name uses the factory ID, known before deployment).
resource lakeAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(lake.id, factory.id, roles.StorageBlobDataContributor)
  scope: lake
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.StorageBlobDataContributor)
    principalId: factory.identity.principalId
    principalType: 'ServicePrincipal'
    description: 'eaas-workload'
  }
}

// One at a time: both endpoints connect to the same factory.
@batchSize(1)
module endpoints 'private-endpoint.bicep' = [
  for endpoint in privateEndpoints: {
    name: 'pep-${name}-${toLower(endpoint.groupId)}'
    params: {
      common: common
      targetName: name
      targetId: factory.id
      groupId: endpoint.groupId
      subnetId: network.peSubnetId
      zoneIds: [network.dnsZoneIds[endpoint.zone]]
    }
  }
]

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: factory
  properties: {
    workspaceId: common.workspaceId
    logAnalyticsDestinationType: 'Dedicated'
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the factory.')
output id string = factory.id

@description('Name of the factory.')
output name string = factory.name

@description('Names of the managed private endpoints to the lake, whose Pending connections the deploy script approves.')
output managedPrivateEndpointNames string[] = [for endpoint in lakeEndpoints: endpoint.name]
