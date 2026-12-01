// The app's one Key Vault: Azure RBAC, soft delete and purge protection, closed unless explicitly allowed.
// Matrix row: Key Vault (every tier); a private endpoint in prod.

import { commonType, networkType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Exposure: public behind a firewall that denies by default, or private (prod).')
param network networkType

@description('Vault name, kv-<app>-<env>-<id>.')
param name string

@description('Days a deleted vault stays recoverable (7-90). Fixed when the vault is created.')
@minValue(7)
@maxValue(90)
param softDeleteDays int

resource vault 'Microsoft.KeyVault/vaults@2026-05-15' = {
  name: name
  location: common.location
  tags: common.tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: softDeleteDays
    enablePurgeProtection: true // cannot be switched off again
    enabledForDeployment: false
    enabledForDiskEncryption: false
    enabledForTemplateDeployment: false // nothing in the pipeline reads a secret back
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    // Always sent: Azure keeps the previous rules when networkAcls is left out. Empty lists mean closed.
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: [for ip in network.allowedIpRanges: { value: ip }]
      virtualNetworkRules: [
        for subnetId in network.allowedSubnetIds: { id: subnetId, ignoreMissingVnetServiceEndpoint: false }
      ]
    }
  }
}

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: vault
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-vault'
  params: {
    common: common
    targetName: name
    targetId: vault.id
    groupId: 'vault'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?vault]
  }
}

@description('Resource ID of the vault.')
output id string = vault.id

@description('Name of the vault.')
output name string = vault.name

@description('Data-plane URI of the vault, for SDKs and Key Vault references.')
output uri string = vault.properties.vaultUri
