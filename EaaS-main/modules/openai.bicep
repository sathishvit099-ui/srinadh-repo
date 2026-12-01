// Azure OpenAI account and model deployments: Entra ID only, a firewall that denies by default, or a private endpoint.
// Matrix row: Azure OpenAI (uat: public behind the firewall; prod: private endpoint).

import { commonType, networkType, grantType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public behind the firewall (uat) or private (prod).')
param network networkType

@description('Account name, oai-<app>-<env>-<id>; also the custom subdomain that Entra ID and private endpoints need.')
param name string

@description('Model deployments, [{ name, model, version, sku, capacity }]; capacity in thousands of tokens a minute.')
param deployments array

@description('Data roles for managed identities on the account, for example CognitiveServicesOpenAIUser.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles

resource account 'Microsoft.CognitiveServices/accounts@2026-09-01' = {
  name: name
  location: common.location
  tags: common.tags
  kind: 'OpenAI'
  sku: {
    name: 'S0'
  }
  properties: {
    customSubDomainName: name
    disableLocalAuth: true
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Deny by default: with empty lists only the private endpoint (prod) and trusted Azure services
    // with a data role get in.
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      // The service rejects /31 and /32 prefixes, so a /32 is sent as a single address.
      ipRules: [for ip in network.allowedIpRanges: { value: endsWith(ip, '/32') ? split(ip, '/')[0] : ip }]
      virtualNetworkRules: [
        for subnetId in network.allowedSubnetIds: { id: subnetId, ignoreMissingVnetServiceEndpoint: false }
      ]
    }
  }
}

// The account accepts one deployment change at a time.
@batchSize(1)
resource modelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2026-09-01' = [
  for d in deployments: {
    parent: account
    name: d.name
    sku: {
      name: d.sku
      capacity: d.capacity
    }
    properties: {
      model: {
        format: 'OpenAI'
        name: d.model
        version: d.version
      }
      // Keep the pinned version until Microsoft retires it, then move to the new default version.
      versionUpgradeOption: 'OnceCurrentVersionExpired'
      raiPolicyName: 'Microsoft.DefaultV2'
    }
  }
]

module privateEndpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-account'
  params: {
    common: common
    targetName: name
    targetId: account.id
    groupId: 'account'
    subnetId: network.peSubnetId
    // ARM may evaluate a skipped module's parameters, and dnsZoneIds is {} outside prod.
    zoneIds: network.private
      ? [network.dnsZoneIds.openai, network.dnsZoneIds.cognitiveservices, network.dnsZoneIds.servicesai]
      : []
  }
  // Wait for the model deployments: the account takes one change at a time.
  dependsOn: [modelDeployment]
}

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: account
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

resource grant 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for g in grants: {
    name: guid(account.id, g.principalId, roles[g.role])
    scope: account
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[g.role])
      principalId: g.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

@description('Resource ID of the account.')
output id string = account.id

@description('Azure OpenAI endpoint, https://<name>.openai.azure.com/.')
output endpoint string = account.properties.endpoint
