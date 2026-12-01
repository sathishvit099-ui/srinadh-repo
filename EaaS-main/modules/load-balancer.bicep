// Internal Standard load balancer for the web VMs: one private frontend, one backend pool, TCP 80 rule and probe.
// Matrix row: Standard Load Balancer (uat, prod). The VM NICs join the pool through vm.bicep loadBalancerPoolId.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Load balancer name, lbi-<app>-<env>.')
param name string

@description('Resource ID of the frontend subnet (snet-vm).')
param subnetId string

@description('true: the frontend IP is spread over zones 1, 2 and 3 (fixed at creation).')
param zoneRedundant bool

var frontendId = resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', name, 'frontend')
var poolId = resourceId('Microsoft.Network/loadBalancers/backendAddressPools', name, 'pool-web')
var probeId = resourceId('Microsoft.Network/loadBalancers/probes', name, 'probe-tcp-80')

resource lb 'Microsoft.Network/loadBalancers@2025-05-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: { name: 'Standard', tier: 'Regional' }
  properties: {
    frontendIPConfigurations: [
      {
        name: 'frontend'
        zones: zoneRedundant ? ['1', '2', '3'] : null
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: subnetId }
        }
      }
    ]
    backendAddressPools: [
      { name: 'pool-web' }
    ]
    // A VM counts as healthy once something listens on TCP 80; until a team deploys a web server, none is.
    probes: [
      {
        name: 'probe-tcp-80'
        properties: { protocol: 'Tcp', port: 80 }
      }
    ]
    loadBalancingRules: [
      {
        name: 'rule-tcp-80'
        properties: {
          frontendIPConfiguration: { id: frontendId }
          backendAddressPool: { id: poolId }
          probe: { id: probeId }
          protocol: 'Tcp'
          frontendPort: 80
          backendPort: 80
          enableTcpReset: true
        }
      }
    ]
  }
}

#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: lb
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the backend pool, for the NICs of the Windows and Linux VMs.')
output backendPoolId string = poolId

@description('Private IP address of the frontend.')
output frontendIp string = lb.properties.frontendIPConfigurations[0].properties.privateIPAddress
