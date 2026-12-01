// Serverless Cosmos DB for NoSQL account: Entra-only data access, TLS 1.2, continuous backup, firewall or private endpoint.
// Matrix row: Cosmos DB.

import { commonType, networkType } from 'types.bicep'

@description('Values every resource module needs. Cosmos DB accepts at most 15 tags.')
param common commonType

@description('Public access behind the firewall (dev, qa, uat) or a private endpoint only (prod).')
param network networkType

@description('Account name, globally unique (cosmos of names()).')
param name string

@description('Spread the account across availability zones. Fixed at creation.')
param zoneRedundant bool

@description('Point-in-time restore window of the continuous backup.')
@allowed(['Continuous7Days', 'Continuous30Days'])
param backupTier string

@description('Object IDs that get the built-in Data Contributor role on the data plane (workload identity, admin groups).')
param dataContributorIds string[]

// Cosmos DB Built-in Data Contributor: a data-plane role definition of the account, not an Azure RBAC role.
var dataContributorRoleId = '00000000-0000-0000-0000-000000000002'

resource account 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' = {
  name: name
  location: common.location
  tags: common.tags
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    // Serverless is fixed at creation and allows a single region.
    capabilities: [{ name: 'EnableServerless' }]
    locations: [
      {
        locationName: common.location
        failoverPriority: 0
        isZoneRedundant: zoneRedundant
      }
    ]
    consistencyPolicy: {
      defaultConsistencyLevel: 'Session'
    }
    backupPolicy: {
      type: 'Continuous'
      continuousModeProperties: {
        tier: backupTier
      }
    }
    // Entra ID only: no account keys or resource tokens, and no key-based database or container changes.
    disableLocalAuth: true
    disableKeyBasedMetadataWriteAccess: true
    minimalTlsVersion: 'Tls12'
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Selected networks: only the listed ranges and subnets get through; empty lists mean closed.
    isVirtualNetworkFilterEnabled: true
    ipRules: [
      for range in network.allowedIpRanges: {
        ipAddressOrRange: endsWith(range, '/32') ? split(range, '/')[0] : range
      }
    ]
    virtualNetworkRules: [
      for subnetId in network.allowedSubnetIds: {
        id: subnetId
        ignoreMissingVNetServiceEndpoint: false
      }
    ]
    // No trusted-service bypass; ARM deployments use the control plane, which the firewall does not affect.
    networkAclBypass: 'None'
  }
}

resource dataContributor 'Microsoft.DocumentDB/databaseAccounts/sqlRoleDefinitions@2026-03-15' existing = {
  parent: account
  name: dataContributorRoleId
}

// One at a time, and before the private endpoint: these writes take an exclusive lock on the account.
@batchSize(1)
resource dataRoleAssignments 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2026-03-15' = [
  for principalId in dataContributorIds: {
    parent: account
    name: guid(account.id, principalId, dataContributorRoleId)
    properties: {
      principalId: principalId
      roleDefinitionId: dataContributor.id
      scope: account.id
    }
  }
]

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-sql'
  params: {
    common: common
    targetName: name
    targetId: account.id
    groupId: 'Sql'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?cosmos]
  }
  dependsOn: [dataRoleAssignments]
}

#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: account
  properties: {
    workspaceId: common.workspaceId
    // Resource-specific tables (CDBDataPlaneRequests and others), as Cosmos DB recommends.
    logAnalyticsDestinationType: 'Dedicated'
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the account.')
output id string = account.id

@description('Account endpoint for the SDKs (Entra ID tokens).')
output endpoint string = account.properties.documentEndpoint
