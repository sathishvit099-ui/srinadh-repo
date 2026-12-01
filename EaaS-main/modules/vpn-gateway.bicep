// Route-based VPN gateway (zone-redundant SKU) in GatewaySubnet with its public IP; no connection is created.
// Matrix row: Azure VPN Gateway (uat, prod). A site-to-site or point-to-site connection is added later by the owner.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Gateway name, vgw-<app>-<env>.')
param name string

@description('Name of the gateway public IP, pip-vgw-<app>-<env>.')
param publicIpName string

@description('Resource ID of GatewaySubnet.')
param subnetId string

@description('Gateway SKU; an AZ (zone-redundant) SKU such as VpnGw1AZ.')
param skuName string = 'VpnGw1AZ'

var diagnostics = {
  workspaceId: common.workspaceId
  logs: [{ categoryGroup: 'allLogs', enabled: true }]
  metrics: [{ category: 'AllMetrics', enabled: true }]
}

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

// Creating a gateway takes 30-45 minutes.
resource gateway 'Microsoft.Network/virtualNetworkGateways@2025-07-01' = {
  name: name
  location: common.location
  tags: common.tags
  properties: {
    gatewayType: 'Vpn'
    vpnType: 'RouteBased'
    sku: { name: skuName, tier: skuName }
    // VpnGw1AZ exists only in generation 1; the larger AZ SKUs are created as generation 2.
    vpnGatewayGeneration: skuName == 'VpnGw1AZ' ? 'Generation1' : 'Generation2'
    ipConfigurations: [
      {
        name: 'default'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: subnetId }
          publicIPAddress: { id: publicIp.id }
        }
      }
    ]
  }
}

#disable-next-line use-recent-api-versions
resource gatewayDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: gateway
  properties: diagnostics
}

#disable-next-line use-recent-api-versions
resource publicIpDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: publicIp
  properties: diagnostics
}

@description('Resource ID of the VPN gateway.')
output id string = gateway.id
