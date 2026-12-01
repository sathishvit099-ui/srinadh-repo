// StorageV2 account with Entra-only data access, TLS 1.2, soft delete and a default-deny firewall or private endpoints.
// Matrix rows: Storage Account (st), Data Lake (dls, isHnsEnabled); also the function app's host storage (stfunc).

import { commonType, networkType, grantType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public access behind the firewall (dev, qa, uat) or private endpoints only (prod).')
param network networkType

@description('Account name: 3-24 lower-case letters and digits, globally unique (st, stFunc or dls of names()).')
param name string

@description('Replication SKU, for example Standard_LRS or Standard_ZRS.')
param skuName string

@description('Hierarchical namespace (Data Lake). Fixed at creation; blob versioning is never turned on with it.')
param isHnsEnabled bool = false

@description('Services that get a private endpoint when private (blob, queue, table, dfs); queue and table also get diagnostics.')
param peGroups string[] = ['blob']

@description('Days a deleted blob or container can be restored.')
param softDeleteDays int

@description('Keep previous versions of overwritten or deleted blobs (not with the hierarchical namespace).')
param versioning bool = false

@description('Names of private blob containers to create.')
param containers string[] = []

@description('Storage data roles for managed identities, granted on the account.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles

// Data-plane logs and metrics of the blob, queue and table services.
var serviceDiagnostics = {
  workspaceId: common.workspaceId
  logs: [{ categoryGroup: 'allLogs', enabled: true }]
  metrics: [{ category: 'AllMetrics', enabled: true }]
}

resource account 'Microsoft.Storage/storageAccounts@2026-04-01' = {
  name: name
  location: common.location
  tags: common.tags
  kind: 'StorageV2'
  sku: {
    name: skuName
  }
  properties: {
    isHnsEnabled: isHnsEnabled
    // Entra ID only: no account keys or SAS, no anonymous blob access.
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    allowBlobPublicAccess: false
    allowCrossTenantReplication: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    encryption: {
      keySource: 'Microsoft.Storage'
      requireInfrastructureEncryption: true
    }
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Only the listed ranges and subnets get through; empty lists mean closed.
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: [
        // The storage firewall rejects /31 and /32 prefixes, so a single address is sent bare.
        for range in network.allowedIpRanges: {
          value: endsWith(range, '/32') ? split(range, '/')[0] : range
          action: 'Allow'
        }
      ]
      virtualNetworkRules: [
        for subnetId in network.allowedSubnetIds: {
          id: subnetId
          action: 'Allow'
        }
      ]
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2026-04-01' = {
  parent: account
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: softDeleteDays
    }
    containerDeleteRetentionPolicy: {
      enabled: true
      days: softDeleteDays
    }
    isVersioningEnabled: versioning && !isHnsEnabled
  }
}

resource blobContainers 'Microsoft.Storage/storageAccounts/blobServices/containers@2026-04-01' = [
  for container in containers: {
    parent: blobService
    name: container
    properties: {
      publicAccess: 'None'
    }
  }
]

// Every StorageV2 account has these services; they are referenced only to attach diagnostics.
resource queueService 'Microsoft.Storage/storageAccounts/queueServices@2026-04-01' existing = {
  parent: account
  name: 'default'
}

resource tableService 'Microsoft.Storage/storageAccounts/tableServices@2026-04-01' existing = {
  parent: account
  name: 'default'
}

resource roleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for grant in grants: {
    name: guid(account.id, grant.principalId, roles[grant.role])
    scope: account
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[grant.role])
      principalId: grant.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

module endpoints 'private-endpoint.bicep' = [
  for groupId in (network.private ? peGroups : []): {
    name: 'pep-${name}-${groupId}'
    params: {
      common: common
      targetName: name
      targetId: account.id
      groupId: groupId
      subnetId: network.peSubnetId
      zoneIds: [network.dnsZoneIds[?groupId]]
    }
  }
]

// The account itself has metrics only; the services carry the data-plane logs.
#disable-next-line use-recent-api-versions
resource accountDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: account
  properties: {
    workspaceId: common.workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

#disable-next-line use-recent-api-versions
resource blobDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: blobService
  properties: serviceDiagnostics
}

#disable-next-line use-recent-api-versions
resource queueDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (contains(peGroups, 'queue')) {
  name: 'diag'
  scope: queueService
  properties: serviceDiagnostics
}

#disable-next-line use-recent-api-versions
resource tableDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (contains(peGroups, 'table')) {
  name: 'diag'
  scope: tableService
  properties: serviceDiagnostics
}

@description('Resource ID of the account.')
output id string = account.id

@description('Name of the account.')
output name string = account.name

@description('Primary blob service URL of the account, ending with a slash.')
output blobEndpoint string = account.properties.primaryEndpoints.blob
