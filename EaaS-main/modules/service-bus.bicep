// Service Bus namespace: Entra ID only, TLS 1.2, an IP firewall that denies by default, or a private endpoint.
// Matrix row: Azure Service Bus (Standard in dev, qa, uat; Premium in prod, because private endpoints need Premium).

import { commonType, networkType, grantType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public behind the IP firewall (dev, qa, uat) or private (prod).')
param network networkType

@description('Namespace name, sb-<app>-<env>-<id>.')
param name string

@description('Standard or Premium.')
param skuName string

@description('Premium messaging units. Not sent for Standard.')
param capacity int = 1

@description('Data roles for managed identities on the namespace, for example ServiceBusDataSender.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles

// Standard has IP rules but no VNet rules, so the NAT IP stands in for the app subnets.
var allowedIps = network.private ? [] : union(network.allowedIpRanges, empty(network.natIp) ? [] : [network.natIp])

resource namespace 'Microsoft.ServiceBus/namespaces@2026-01-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: {
    name: skuName
    capacity: skuName == 'Premium' ? capacity : null
  }
  properties: {
    disableLocalAuth: true
    minimumTlsVersion: '1.2'
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
  }
}

// Deny by default: only the listed IPs get in (outside prod the list always holds the NAT IP; Service Bus treats a
// namespace without any rule as open). Trusted Azure services (for example Event Grid delivery with a managed identity)
// pass the firewall only on Premium, still with a data role: Standard has no trusted-services option.
resource firewall 'Microsoft.ServiceBus/namespaces/networkRuleSets@2026-01-01' = {
  parent: namespace
  name: 'default'
  properties: {
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    defaultAction: 'Deny'
    trustedServiceAccessEnabled: skuName == 'Premium'
    ipRules: [for ip in allowedIps: { ipMask: ip, action: 'Allow' }]
  }
}

module privateEndpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-namespace'
  params: {
    common: common
    targetName: name
    targetId: namespace.id
    groupId: 'namespace'
    subnetId: network.peSubnetId
    // ARM may evaluate a skipped module's parameters, and dnsZoneIds is {} outside prod.
    zoneIds: network.private ? [network.dnsZoneIds.servicebus] : []
  }
  // The namespace takes one change at a time.
  dependsOn: [firewall]
}

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: namespace
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

resource grant 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for g in grants: {
    name: guid(namespace.id, g.principalId, roles[g.role])
    scope: namespace
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[g.role])
      principalId: g.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

@description('Resource ID of the namespace.')
output id string = namespace.id

@description('Service Bus endpoint, https://<name>.servicebus.windows.net:443/.')
output endpoint string = namespace.properties.serviceBusEndpoint
