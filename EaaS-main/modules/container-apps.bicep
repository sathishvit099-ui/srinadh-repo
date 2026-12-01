// Container Apps environment (Consumption workload profile) in snet-aca, without apps: teams deploy their own.
// Matrix row: ACA. Internal in every tier (reached from the VNet only), with a private DNS zone for its default domain.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Environment name (cae of names()).')
param name string

@description('Name of the resource group Azure creates for the environment\'s infrastructure (rgCaeInfra of names()). Fixed at creation.')
param infrastructureResourceGroup string

@description('Resource ID of snet-aca, delegated to Microsoft.App/environments. Fixed at creation.')
param subnetId string

@description('true (every tier): reachable only from the VNet through an internal load balancer. false: public ingress, which no NSG can filter. Fixed at creation.')
param internal bool

@description('Spread the environment across availability zones. Fixed at creation.')
param zoneRedundant bool

@description('Resource ID of the app VNet that the default-domain zone of an internal environment is linked to. Empty when external.')
param vnetId string = ''

resource managedEnvironment 'Microsoft.App/managedEnvironments@2026-07-01' = {
  name: name
  location: common.location
  tags: common.tags
  properties: {
    workloadProfiles: [{ name: 'Consumption', workloadProfileType: 'Consumption' }]
    infrastructureResourceGroup: infrastructureResourceGroup
    vnetConfiguration: { infrastructureSubnetId: subnetId, internal: internal }
    zoneRedundant: zoneRedundant
    // An internal environment accepts only Disabled.
    publicNetworkAccess: internal ? 'Disabled' : 'Enabled'
    // Encrypts the traffic between apps inside the environment.
    peerTrafficConfiguration: { encryption: { enabled: true } }
    // App logs flow through the diagnostic setting below, so no workspace key is involved.
    appLogsConfiguration: { destination: 'azure-monitor' }
  }
}

#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: managedEnvironment
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

// Internal: <app>.<default domain> and the domain itself resolve to the internal load balancer from the VNet.
// The zone name is known only after the environment exists, so the zone is a module.
module zone 'private-dns-zone.bicep' = if (internal) {
  name: 'dns-${name}'
  params: {
    tags: common.tags
    zoneName: managedEnvironment.properties.defaultDomain
    vnetId: vnetId
    aRecords: [
      { name: '*', ip: managedEnvironment.properties.staticIp }
      { name: '@', ip: managedEnvironment.properties.staticIp }
    ]
  }
}

@description('Resource ID of the environment.')
output id string = managedEnvironment.id

@description('Default domain of the environment: an app is reached at <app>.<defaultDomain>.')
output defaultDomain string = managedEnvironment.properties.defaultDomain

@description('Ingress IP of the environment: public when external, the internal load balancer IP when internal.')
output staticIp string = managedEnvironment.properties.staticIp
