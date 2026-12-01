// Azure Managed Redis cluster and its database: Entra-only access (access keys off), TLS 1.2, private endpoint in prod.
// Matrix row: Azure Redis Cache. It has no IP firewall, so public access relies on Entra ID alone (documented exception).

import { commonType, networkType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public access with Entra ID only (dev, qa, uat) or a private endpoint only (prod).')
param network networkType

@description('Cluster name, globally unique (redis of names()).')
param name string

@description('Azure Managed Redis SKU, for example Balanced_B0.')
param skuName string

@description('Replicated, zone-redundant data. It can be turned on later but never off again.')
param highAvailability bool

@description('Object IDs of managed identities that get the default data access policy (Entra groups are not supported).')
param accessPrincipalIds string[]

resource cluster 'Microsoft.Cache/redisEnterprise@2025-07-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: {
    name: skuName
  }
  properties: {
    highAvailability: highAvailability ? 'Enabled' : 'Disabled'
    minimumTlsVersion: '1.2'
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
  }
}

// The only database a cluster can have: TLS clients on port 10000, Entra ID tokens only.
// The clustering policy is fixed at creation.
resource database 'Microsoft.Cache/redisEnterprise/databases@2025-07-01' = {
  parent: cluster
  name: 'default'
  properties: {
    clientProtocol: 'Encrypted'
    port: 10000
    clusteringPolicy: 'OSSCluster'
    evictionPolicy: 'VolatileLRU'
    accessKeysAuthentication: 'Disabled'
  }
}

// One at a time: the cluster accepts one update at a time. Names allow only letters and digits.
@batchSize(1)
resource accessAssignments 'Microsoft.Cache/redisEnterprise/databases/accessPolicyAssignments@2025-07-01' = [
  for principalId in accessPrincipalIds: {
    parent: database
    name: replace(principalId, '-', '')
    properties: {
      accessPolicyName: 'default'
      user: {
        objectId: principalId
      }
    }
  }
]

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-redisenterprise'
  params: {
    common: common
    targetName: name
    targetId: cluster.id
    groupId: 'redisEnterprise'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?redis]
  }
  dependsOn: [database, accessAssignments]
}

// The cluster has metrics only; the database has the connection logs only.
#disable-next-line use-recent-api-versions
resource clusterDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: cluster
  properties: {
    workspaceId: common.workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

#disable-next-line use-recent-api-versions
resource databaseDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: database
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
  }
}

@description('Resource ID of the cluster.')
output id string = cluster.id

@description('Host name clients connect to over TLS on port 10000.')
output hostName string = cluster.properties.hostName
