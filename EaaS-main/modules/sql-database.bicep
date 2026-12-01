// Azure SQL logical server with one serverless database: Entra-only sign-in, TLS 1.2, auditing, firewall or private endpoint.
// Matrix row: Azure SQL.

import { commonType, networkType, entraAdminType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public access behind the firewall (dev, qa, uat) or a private endpoint only (prod).')
param network networkType

@description('Server name, globally unique (sql of names()).')
param name string

@description('Database name (sqlDb of names()).')
param databaseName string

@description('Serverless database SKU, for example GP_S_Gen5_1.')
param skuName string

@description('Minutes without activity before the database pauses; -1 turns auto-pause off.')
param autoPauseDelayMinutes int

@description('Spread the database across availability zones.')
param zoneRedundant bool

@description('Point-in-time restore window in days (1-35).')
param backupRetentionDays int

@description('Redundancy of the backup storage.')
@allowed(['Local', 'Geo'])
param backupStorageRedundancy string

@description('Entra group that administers the server: the tier admin group.')
param entraAdmin entraAdminType

resource server 'Microsoft.Sql/servers@2025-01-01' = {
  name: name
  location: common.location
  tags: common.tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    version: '12.0'
    minimalTlsVersion: '1.2'
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Entra-only: no SQL admin login or password is sent, and SQL authentication is refused.
    administrators: {
      administratorType: 'ActiveDirectory'
      principalType: entraAdmin.principalType
      login: entraAdmin.name
      sid: entraAdmin.objectId
      tenantId: tenant().tenantId
      azureADOnlyAuthentication: true
    }
  }
}

// The inline administrators block applies only at creation; these two children enforce it on every deploy.
resource admin 'Microsoft.Sql/servers/administrators@2025-01-01' = {
  parent: server
  name: 'ActiveDirectory'
  properties: {
    administratorType: 'ActiveDirectory'
    login: entraAdmin.name
    sid: entraAdmin.objectId
    tenantId: tenant().tenantId
  }
}

resource entraOnly 'Microsoft.Sql/servers/azureADOnlyAuthentications@2025-01-01' = {
  parent: server
  name: 'Default'
  properties: {
    azureADOnlyAuthentication: true
  }
  dependsOn: [admin]
}

// Public access admits only the allowed ranges and the app subnets (Microsoft.Sql service endpoint).
// There is deliberately no 0.0.0.0 "allow Azure services" rule. Rules are named by position.
resource firewallRules 'Microsoft.Sql/servers/firewallRules@2025-01-01' = [
  for (range, i) in (network.private ? [] : network.allowedIpRanges): {
    parent: server
    name: 'allowed-ip-range-${i}'
    properties: {
      startIpAddress: contains(range, '/') ? parseCidr(range).network : range
      endIpAddress: contains(range, '/') ? parseCidr(range).broadcast : range
    }
  }
]

// One at a time: parallel VNet rule writes on one server conflict.
@batchSize(1)
resource vnetRules 'Microsoft.Sql/servers/virtualNetworkRules@2025-01-01' = [
  for subnetId in (network.private ? [] : network.allowedSubnetIds): {
    parent: server
    name: last(split(subnetId, '/'))
    properties: {
      virtualNetworkSubnetId: subnetId
      ignoreMissingVnetServiceEndpoint: false
    }
  }
]

// Defender for SQL threat detection; the plan itself is enabled per subscription by setup.
resource threatDetection 'Microsoft.Sql/servers/securityAlertPolicies@2025-01-01' = {
  parent: server
  name: 'Default'
  properties: {
    state: 'Enabled'
  }
}

// Server auditing reaches Log Analytics through a diagnostic setting on master, which must exist first.
resource master 'Microsoft.Sql/servers/databases@2025-01-01' existing = {
  parent: server
  name: 'master'
}

#disable-next-line use-recent-api-versions
resource auditDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: master
  properties: {
    workspaceId: common.workspaceId
    logs: [{ category: 'SQLSecurityAuditEvents', enabled: true }]
  }
}

resource auditing 'Microsoft.Sql/servers/auditingSettings@2025-01-01' = {
  parent: server
  name: 'default'
  properties: {
    state: 'Enabled'
    isAzureMonitorTargetEnabled: true
    auditActionsAndGroups: [
      'BATCH_COMPLETED_GROUP'
      'SUCCESSFUL_DATABASE_AUTHENTICATION_GROUP'
      'FAILED_DATABASE_AUTHENTICATION_GROUP'
    ]
  }
  dependsOn: [auditDiagnostics]
}

resource database 'Microsoft.Sql/servers/databases@2025-01-01' = {
  parent: server
  name: databaseName
  location: common.location
  tags: common.tags
  sku: {
    name: skuName
    tier: 'GeneralPurpose'
  }
  properties: {
    autoPauseDelay: autoPauseDelayMinutes
    minCapacity: json('0.5')
    zoneRedundant: zoneRedundant
    requestedBackupStorageRedundancy: backupStorageRedundancy
  }
}

// Encryption, then the restore window: overlapping writes on one database fail (ConflictingDatabaseOperation).
resource encryption 'Microsoft.Sql/servers/databases/transparentDataEncryption@2025-01-01' = {
  parent: database
  name: 'current'
  properties: {
    state: 'Enabled'
  }
}

resource shortTermRetention 'Microsoft.Sql/servers/databases/backupShortTermRetentionPolicies@2025-01-01' = {
  parent: database
  name: 'default'
  properties: {
    retentionDays: backupRetentionDays
  }
  dependsOn: [encryption]
}

#disable-next-line use-recent-api-versions
resource databaseDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: database
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-sqlserver'
  params: {
    common: common
    targetName: name
    targetId: server.id
    groupId: 'sqlServer'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?sqlServer]
  }
}

@description('Resource ID of the server.')
output id string = server.id

@description('Fully qualified domain name of the server.')
output fqdn string = server.properties.fullyQualifiedDomainName
