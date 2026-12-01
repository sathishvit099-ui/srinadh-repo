// Event Grid custom topic: Entra ID publishing only, TLS 1.2, inbound IP rules, or a private endpoint.
// Matrix row: Azure Event Grid (public with IP rules in dev, qa, uat; private endpoint in prod).

import { commonType, networkType, grantType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public with IP rules (dev, qa, uat) or private (prod).')
param network networkType

@description('Topic name, evgt-<app>-<env>-<id>.')
param name string

@description('Data roles for managed identities on the topic, for example EventGridDataSender.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles

// Topics have IP rules but no VNet rules, so the NAT IP stands in for the app subnets.
var allowedIps = network.private ? [] : union(network.allowedIpRanges, empty(network.natIp) ? [] : [network.natIp])

resource topic 'Microsoft.EventGrid/topics@2025-02-15' = {
  name: name
  location: common.location
  tags: common.tags
  properties: {
    disableLocalAuth: true
    minimumTlsVersionAllowed: '1.2'
    // A topic without IP rules accepts every address, so an empty list closes the public endpoint instead.
    publicNetworkAccess: empty(allowedIps) ? 'Disabled' : 'Enabled'
    inboundIpRules: [for ip in allowedIps: { ipMask: contains(ip, '/') ? ip : '${ip}/32', action: 'Allow' }]
  }
}

module privateEndpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-topic'
  params: {
    common: common
    targetName: name
    targetId: topic.id
    groupId: 'topic'
    subnetId: network.peSubnetId
    // ARM may evaluate a skipped module's parameters, and dnsZoneIds is {} outside prod.
    zoneIds: network.private ? [network.dnsZoneIds.eventgrid] : []
  }
}

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: topic
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

resource grant 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for g in grants: {
    name: guid(topic.id, g.principalId, roles[g.role])
    scope: topic
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[g.role])
      principalId: g.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

@description('Resource ID of the topic.')
output id string = topic.id

@description('Publishing endpoint, https://<name>.<region>-1.eventgrid.azure.net/api/events.')
output endpoint string = topic.properties.endpoint
