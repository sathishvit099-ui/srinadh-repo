// Azure Bastion Standard with native-client tunnelling (Entra ID sign-in to the VMs) and its public IP.
// Matrix row: Azure Bastion (prod). Shareable links, IP-based connection and file copy stay off.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Bastion name, bas-<app>-<env>.')
param name string

@description('Name of the Bastion public IP, pip-bas-<app>-<env>.')
param publicIpName string

@description('Resource ID of AzureBastionSubnet.')
param subnetId string

@description('Number of Bastion instances; each one carries a share of the sessions.')
@minValue(2)
@maxValue(50)
param scaleUnits int = 2

var diagnostics = {
  workspaceId: common.workspaceId
  logs: [{ categoryGroup: 'allLogs', enabled: true }]
  metrics: [{ category: 'AllMetrics', enabled: true }]
}

// Bastion needs a zone-redundant Standard IP. The Bastion host itself takes no zones: that support is still preview.
resource publicIp 'Microsoft.Network/publicIPAddresses@2025-07-01' = {
  name: publicIpName
  location: common.location
  tags: common.tags
  sku: { name: 'Standard', tier: 'Regional' }
  zones: ['1', '2', '3']
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource bastion 'Microsoft.Network/bastionHosts@2025-07-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: { name: 'Standard' }
  properties: {
    scaleUnits: scaleUnits
    enableTunneling: true
    enableShareableLink: false
    enableIpConnect: false
    enableFileCopy: false
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: { id: subnetId }
          publicIPAddress: { id: publicIp.id }
        }
      }
    ]
  }
}

#disable-next-line use-recent-api-versions
resource bastionDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: bastion
  properties: diagnostics
}

#disable-next-line use-recent-api-versions
resource publicIpDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: publicIp
  properties: diagnostics
}

@description('Resource ID of the Bastion host.')
output id string = bastion.id
