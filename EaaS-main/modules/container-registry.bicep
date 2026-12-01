// Azure Container Registry with Entra-only access (admin user and anonymous pull off) and a private endpoint in prod.
// Matrix row: ACR. Standard has no IP firewall, so outside prod it relies on Entra ID alone (documented exception).

import { commonType, networkType, grantType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public with Entra ID only (Standard; dev, qa, uat) or a private endpoint only (Premium; prod).')
param network networkType

@description('Registry name: 5-50 letters and digits, globally unique (cr of names()).')
param name string

@description('Registry SKU: Standard, or Premium (needed for the private endpoint and the export policy).')
param skuName string

@description('Sets the legacy zoneRedundancy flag (prod). In regions with zones every registry, of any SKU, is zone-redundant anyway.')
param zoneRedundant bool = false

@description('Roles for managed identities on the registry, for example AcrPull.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: { name: skuName }
  properties: {
    adminUserEnabled: false
    anonymousPullEnabled: false
    // Keeps AcrPull and AcrPush effective; the ABAC repository mode would ignore them.
    roleAssignmentMode: 'LegacyRegistryPermissions'
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Trusted Azure services (for example Defender image scanning) still reach a private registry.
    networkRuleBypassOptions: 'AzureServices'
    zoneRedundancy: zoneRedundant ? 'Enabled' : 'Disabled'
    // A private registry also refuses exports (import into another registry, transfer): no copy leaves the network.
    policies: network.private ? { exportPolicy: { status: 'disabled' } } : null
  }
}

resource roleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for grant in grants: {
    name: guid(registry.id, grant.principalId, roles[grant.role])
    scope: registry
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[grant.role])
      principalId: grant.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-registry'
  params: {
    common: common
    targetName: name
    targetId: registry.id
    groupId: 'registry'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?registry]
  }
}

#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: registry
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the registry.')
output id string = registry.id

@description('Name of the registry.')
output name string = registry.name

@description('Login server, for example cr<app><env><id>.azurecr.io.')
output loginServer string = registry.properties.loginServer
