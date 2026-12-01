// PostgreSQL 17 flexible server: Entra-only sign-in, TLS 1.2, native backups, firewall or private endpoint.
// Matrix row: PostgreSQL.

import { commonType, networkType, entraAdminType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Public access behind the firewall (dev, qa, uat) or a private endpoint only (prod).')
param network networkType

@description('Server name, globally unique (psql of names()).')
param name string

@description('Compute SKU, for example Standard_B1ms or Standard_D2ds_v5.')
param skuName string

@description('Compute tier of the SKU.')
@allowed(['Burstable', 'GeneralPurpose', 'MemoryOptimized'])
param skuTier string

@description('Initial storage in GiB (Premium SSD). Autogrow doubles it when it runs low; storage never shrinks.')
param storageGb int = 32

@description('Storage the server has now in GiB (existing.postgresStorageGb), 0 when it does not exist. Autogrow raises it outside the template.')
param currentStorageGb int = 0

@description('Zone-redundant high availability (GeneralPurpose or MemoryOptimized only).')
param highAvailability bool

@description('Copy backups to the paired region. Fixed at creation.')
param geoRedundantBackup bool

@description('Point-in-time restore window in days (7-35).')
param backupRetentionDays int

@description('Entra group that administers the server: the tier admin group.')
param entraAdmin entraAdminType

// Public access has no VNet rules, so the NAT gateway IP admits the app subnets' outbound traffic.
// Rules are named by position, so a changed range updates its rule in place.
var rangeRules = [
  for (range, i) in network.allowedIpRanges: {
    name: 'allowed-ip-range-${i}'
    start: contains(range, '/') ? parseCidr(range).network : range
    end: contains(range, '/') ? parseCidr(range).broadcast : range
  }
]
var natRule = empty(network.natIp) ? [] : [{ name: 'nat-gateway-egress', start: network.natIp, end: network.natIp }]
var firewallRules = network.private ? [] : concat(rangeRules, natRule)

resource server 'Microsoft.DBforPostgreSQL/flexibleServers@2025-08-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: {
    name: skuName
    tier: skuTier
  }
  properties: {
    version: '17'
    // Entra ID only: no administrator login or password exists.
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Disabled'
      tenantId: tenant().tenantId
    }
    // Storage can only grow: after an autogrow, a redeploy keeps the larger size instead of asking Azure to shrink it.
    storage: {
      storageSizeGB: max(storageGb, currentStorageGb)
      autoGrow: 'Enabled'
    }
    highAvailability: {
      mode: highAvailability ? 'ZoneRedundant' : 'Disabled'
    }
    backup: {
      backupRetentionDays: backupRetentionDays
      geoRedundantBackup: geoRedundantBackup ? 'Enabled' : 'Disabled'
    }
    network: {
      publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    }
    // Planned maintenance on Sundays from 01:00 UTC.
    maintenanceWindow: {
      customWindow: 'Enabled'
      dayOfWeek: 0
      startHour: 1
      startMinute: 0
    }
  }
}

// The server accepts one change at a time (parallel writes fail with ServerBusy, and the Entra admin
// cannot be set while the server is busy), so every write below waits for the one before.
@batchSize(1)
resource firewall 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2025-08-01' = [
  for rule in firewallRules: {
    parent: server
    name: rule.name
    properties: {
      startIpAddress: rule.start
      endIpAddress: rule.end
    }
  }
]

resource admin 'Microsoft.DBforPostgreSQL/flexibleServers/administrators@2025-08-01' = {
  parent: server
  name: entraAdmin.objectId
  properties: {
    principalName: entraAdmin.name
    principalType: entraAdmin.principalType
    tenantId: tenant().tenantId
  }
  dependsOn: [firewall]
}

// TLS 1.2 or newer and no unencrypted connections: the service defaults, enforced on every deploy.
resource secureTransport 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = {
  parent: server
  name: 'require_secure_transport'
  properties: {
    value: 'on'
    source: 'user-override'
  }
  dependsOn: [admin]
}

resource minTls 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = {
  parent: server
  name: 'ssl_min_protocol_version'
  properties: {
    value: 'TLSv1.2'
    source: 'user-override'
  }
  dependsOn: [secureTransport]
}

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-postgresqlserver'
  params: {
    common: common
    targetName: name
    targetId: server.id
    groupId: 'postgresqlServer'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?postgresqlServer]
  }
  dependsOn: [minTls]
}

#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: server
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the server.')
output id string = server.id

@description('Fully qualified domain name of the server.')
output fqdn string = server.properties.fullyQualifiedDomainName
