// App VNet (/20): 11 fixed subnets (incl. the reserved snet-appgw), 6 NSGs, a NAT gateway with one public IP.
// Footer item: Networking (every tier). Subnets are declared inline only, so a redeploy never deletes one in use.

import { commonType, existingType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Names of the app (names() of environments/naming.bicep).')
param names object

@description('The app\'s /20, for example 10.16.0.0/20. Every subnet is a fixed slice of it.')
param addressPrefix string

@description('true (dev, qa, uat): service endpoints on the app subnets for the PaaS firewalls. false (prod): none.')
param serviceEndpoints bool

@description('ALLOWED_IP_RANGES (IPv4 or CIDR): 80/443 into nsg-appgw in dev and qa. Empty = no such rule.')
param allowedIpRanges string[]

@description('true (uat, prod): nsg-appgw admits 80/443 from Azure Front Door only. false (dev, qa): allowedIpRanges.')
param appGwFrontDoorOnly bool

@description('What exists already: nsg-appgw and nsg-dbw are created once and afterwards only referenced.')
param existing existingType

// Slices of the /20 (example 10.16.0.0/20). cidrSubnet(addressPrefix, 22, 3) = 10.16.12.0/22 stays free.
var prefix = {
  vm: cidrSubnet(addressPrefix, 24, 0) // 10.16.0.0/24
  pe: cidrSubnet(addressPrefix, 24, 1) // 10.16.1.0/24
  app: cidrSubnet(addressPrefix, 24, 2) // 10.16.2.0/24
  func: cidrSubnet(addressPrefix, 24, 3) // 10.16.3.0/24
  appgw: cidrSubnet(addressPrefix, 24, 4) // 10.16.4.0/24
  gateway: cidrSubnet(addressPrefix, 24, 5) // 10.16.5.0/24
  bastion: cidrSubnet(addressPrefix, 24, 6) // 10.16.6.0/24
  dbwHost: cidrSubnet(addressPrefix, 24, 7) // 10.16.7.0/24
  dbwContainer: cidrSubnet(addressPrefix, 24, 8) // 10.16.8.0/24
  aks: cidrSubnet(addressPrefix, 24, 9) // 10.16.9.0/24
  aca: cidrSubnet(addressPrefix, 23, 5) // 10.16.10.0/23
}

// Service endpoints let the PaaS firewalls admit the app subnets by VNet rule (dev, qa, uat).
var appEndpoints = serviceEndpoints
  ? [
      { service: 'Microsoft.KeyVault' }
      { service: 'Microsoft.Storage' }
      { service: 'Microsoft.Sql' }
      { service: 'Microsoft.AzureCosmosDB' }
      { service: 'Microsoft.CognitiveServices' }
    ]
  : []
var appGwEndpoints = serviceEndpoints ? [{ service: 'Microsoft.Web' }, { service: 'Microsoft.KeyVault' }] : []

// NSG rules, two lines each. sources and ports are lists; the NSG resource below turns each into an Azure rule.
var managementPorts = ['22', '3389', '5985', '5986']

// Workload subnets never open RDP, SSH or WinRM sessions to other hosts (lateral movement) or to the internet.
var denyManagementOutbound = {
  name: 'DenyManagementOutbound', priority: 4000, direction: 'Outbound', access: 'Deny', protocol: 'Tcp'
  sources: ['*'], destination: '*', ports: managementPorts
}

// VMs: RDP/SSH only from Azure Bastion, web traffic from inside the VNet, no other management traffic.
var vmRules = [
  { name: 'AllowBastionInbound', priority: 100, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
    sources: [prefix.bastion], destination: '*', ports: ['22', '3389'] }
  { name: 'AllowWebFromVnetInbound', priority: 110, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
    sources: ['VirtualNetwork'], destination: '*', ports: ['80', '443'] }
  { name: 'DenyManagementInbound', priority: 4000, direction: 'Inbound', access: 'Deny', protocol: 'Tcp'
    sources: ['*'], destination: '*', ports: managementPorts }
  denyManagementOutbound
]

// Container Apps: no inbound rule of its own. The environment is internal in every tier, so its apps are reached only
// from the VNet (for example through the manual Application Gateway), which the default NSG rules admit.
var acaRules = [denyManagementOutbound]

// The Application Gateway v2 the owner builds by hand: platform ports, web traffic from Front Door (uat, prod) or
// ALLOWED_IP_RANGES (dev, qa; no rule when empty). No outbound rules at all: the gateway must keep its outbound access.
var appGwWebSources = appGwFrontDoorOnly ? ['AzureFrontDoor.Backend'] : allowedIpRanges
var appGwWebInbound = {
  name: 'AllowWebInbound', priority: 120, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
  sources: appGwWebSources, destination: prefix.appgw, ports: ['80', '443']
}
var appGwRules = concat(
  [
    { name: 'AllowGatewayManagerInbound', priority: 100, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
      sources: ['GatewayManager'], destination: '*', ports: ['65200-65535'] }
    { name: 'AllowAzureLoadBalancerInbound', priority: 110, direction: 'Inbound', access: 'Allow', protocol: '*'
      sources: ['AzureLoadBalancer'], destination: '*', ports: ['*'] }
  ],
  empty(appGwWebSources) ? [] : [appGwWebInbound]
)

// Azure Bastion: the complete rule set Bastion requires; a partial set breaks it.
var bastionRules = [
  { name: 'AllowHttpsInbound', priority: 120, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
    sources: ['Internet'], destination: '*', ports: ['443'] }
  { name: 'AllowGatewayManagerInbound', priority: 130, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
    sources: ['GatewayManager'], destination: '*', ports: ['443'] }
  { name: 'AllowAzureLoadBalancerInbound', priority: 140, direction: 'Inbound', access: 'Allow', protocol: 'Tcp'
    sources: ['AzureLoadBalancer'], destination: '*', ports: ['443'] }
  { name: 'AllowBastionHostCommunication', priority: 150, direction: 'Inbound', access: 'Allow', protocol: '*'
    sources: ['VirtualNetwork'], destination: 'VirtualNetwork', ports: ['8080', '5701'] }
  { name: 'AllowSshRdpOutbound', priority: 100, direction: 'Outbound', access: 'Allow', protocol: '*'
    sources: ['*'], destination: 'VirtualNetwork', ports: ['22', '3389'] }
  { name: 'AllowAzureCloudOutbound', priority: 110, direction: 'Outbound', access: 'Allow', protocol: 'Tcp'
    sources: ['*'], destination: 'AzureCloud', ports: ['443'] }
  { name: 'AllowBastionCommunication', priority: 120, direction: 'Outbound', access: 'Allow', protocol: '*'
    sources: ['VirtualNetwork'], destination: 'VirtualNetwork', ports: ['8080', '5701'] }
  { name: 'AllowHttpOutbound', priority: 130, direction: 'Outbound', access: 'Allow', protocol: '*'
    sources: ['*'], destination: 'Internet', ports: ['80'] }
]

// The NSGs this run writes. nsg-appgw and nsg-dbw are written only while they do not exist: afterwards the owner
// (gateway listener ports) or Databricks (its own rules) manages them, and the subnets only reference them by name.
var nsgs = concat(
  [
    { name: names.nsgVm, rules: vmRules }
    { name: names.nsgDefault, rules: [denyManagementOutbound] }
    { name: names.nsgAca, rules: acaRules }
    { name: names.nsgBastion, rules: bastionRules }
  ],
  existing.appGwNsg ? [] : [{ name: names.nsgAppGw, rules: appGwRules }],
  existing.databricksNsg ? [] : [{ name: names.nsgDbw, rules: [] }]
)

resource nsg 'Microsoft.Network/networkSecurityGroups@2025-07-01' = [
  for n in nsgs: {
    name: n.name
    location: common.location
    tags: common.tags
    properties: {
      // Azure accepts service tags and '*' only in the single-value fields, so a single value goes there.
      securityRules: [
        for r in n.rules: {
          name: r.name
          properties: {
            priority: r.priority
            direction: r.direction
            access: r.access
            protocol: r.protocol
            sourceAddressPrefix: length(r.sources) == 1 ? r.sources[0] : null
            sourceAddressPrefixes: length(r.sources) == 1 ? [] : r.sources
            sourcePortRange: '*'
            destinationAddressPrefix: r.destination
            destinationPortRange: length(r.ports) == 1 ? r.ports[0] : null
            destinationPortRanges: length(r.ports) == 1 ? [] : r.ports
          }
        }
      ]
    }
  }
]

resource natIp 'Microsoft.Network/publicIPAddresses@2025-07-01' = {
  name: names.pipNat
  location: common.location
  tags: common.tags
  sku: { name: 'Standard' }
  zones: ['1', '2', '3']
  properties: { publicIPAllocationMethod: 'Static' }
}

// Standard NAT gateway without a zone (it accepts the zone-redundant IP): static egress for the workload subnets.
resource nat 'Microsoft.Network/natGateways@2025-07-01' = {
  name: names.nat
  location: common.location
  tags: common.tags
  sku: { name: 'Standard' }
  properties: { publicIpAddresses: [{ id: natIp.id }] }
}

// The subnet list is authoritative. snet-appgw is reserved for the owner's Application Gateway: no delegation,
// no NAT gateway, no route table. Bastion, gateway and Databricks subnets exist in every tier (one address plan).
var subnetList = [
  { name: 'snet-vm', prefix: prefix.vm, nsg: names.nsgVm, nat: true
    delegation: '', endpoints: appEndpoints }
  { name: 'snet-pe', prefix: prefix.pe, nsg: names.nsgDefault, nat: false
    delegation: '', endpoints: [] }
  { name: 'snet-app', prefix: prefix.app, nsg: names.nsgDefault, nat: true
    delegation: 'Microsoft.Web/serverFarms', endpoints: appEndpoints }
  { name: 'snet-func', prefix: prefix.func, nsg: names.nsgDefault, nat: true
    delegation: 'Microsoft.App/environments', endpoints: appEndpoints }
  { name: 'snet-appgw', prefix: prefix.appgw, nsg: names.nsgAppGw, nat: false
    delegation: '', endpoints: appGwEndpoints }
  { name: 'GatewaySubnet', prefix: prefix.gateway, nsg: '', nat: false // an NSG is not supported here
    delegation: '', endpoints: [] }
  { name: 'AzureBastionSubnet', prefix: prefix.bastion, nsg: names.nsgBastion, nat: false
    delegation: '', endpoints: [] }
  { name: 'snet-dbw-host', prefix: prefix.dbwHost, nsg: names.nsgDbw, nat: true
    delegation: 'Microsoft.Databricks/workspaces', endpoints: [] }
  { name: 'snet-dbw-container', prefix: prefix.dbwContainer, nsg: names.nsgDbw, nat: true
    delegation: 'Microsoft.Databricks/workspaces', endpoints: [] }
  { name: 'snet-aks', prefix: prefix.aks, nsg: names.nsgDefault, nat: true
    delegation: '', endpoints: appEndpoints }
  { name: 'snet-aca', prefix: prefix.aca, nsg: names.nsgAca, nat: true
    delegation: 'Microsoft.App/environments', endpoints: appEndpoints }
]

resource vnet 'Microsoft.Network/virtualNetworks@2025-07-01' = {
  name: names.vnet
  location: common.location
  tags: common.tags
  dependsOn: [nsg] // the subnets reference the NSGs by name
  properties: {
    addressSpace: { addressPrefixes: [addressPrefix] }
    subnets: [
      for s in subnetList: {
        name: s.name
        properties: {
          addressPrefix: s.prefix
          networkSecurityGroup: empty(s.nsg) ? null : { id: resourceId('Microsoft.Network/networkSecurityGroups', s.nsg) }
          natGateway: s.nat ? { id: nat.id } : null
          delegations: empty(s.delegation) ? [] : [{ name: s.delegation, properties: { serviceName: s.delegation } }]
          serviceEndpoints: s.endpoints
          privateEndpointNetworkPolicies: s.name == 'snet-pe' ? 'NetworkSecurityGroupEnabled' : 'Disabled'
          // Azure's gateway and Bastion subnets keep the platform default; every other subnet is private.
          defaultOutboundAccess: contains(['GatewaySubnet', 'AzureBastionSubnet'], s.name) ? null : false
        }
      }
    ]
  }
}

// Diagnostics. NSGs have logs only, the NAT gateway has none. Every NSG gets its setting on every run: the ones this run
// writes through nsg, and nsg-appgw and nsg-dbw on later runs through an existing reference. Azure rejects a template
// that declares the same resource twice (written and existing), so each NSG appears in exactly one of the two lists.
var allLogs = [{ categoryGroup: 'allLogs', enabled: true }]
var allMetrics = [{ category: 'AllMetrics', enabled: true }]
var keptNsgNames = concat(existing.appGwNsg ? [names.nsgAppGw] : [], existing.databricksNsg ? [names.nsgDbw] : [])

resource keptNsg 'Microsoft.Network/networkSecurityGroups@2025-07-01' existing = [
  for name in keptNsgNames: {
    name: name
  }
]

#disable-next-line use-recent-api-versions
resource nsgDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = [
  for i in range(0, length(nsgs)): {
    name: 'diag'
    scope: nsg[i]
    properties: { workspaceId: common.workspaceId, logs: allLogs }
  }
]

#disable-next-line use-recent-api-versions
resource keptNsgDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = [
  for i in range(0, length(keptNsgNames)): {
    name: 'diag'
    scope: keptNsg[i]
    properties: { workspaceId: common.workspaceId, logs: allLogs }
  }
]

#disable-next-line use-recent-api-versions
resource natIpDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: natIp
  properties: { workspaceId: common.workspaceId, logs: allLogs, metrics: allMetrics }
}

#disable-next-line use-recent-api-versions
resource vnetDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: vnet
  properties: { workspaceId: common.workspaceId, logs: allLogs, metrics: allMetrics }
}

var subnetIds = {
  vm: '${vnet.id}/subnets/snet-vm'
  pe: '${vnet.id}/subnets/snet-pe'
  app: '${vnet.id}/subnets/snet-app'
  func: '${vnet.id}/subnets/snet-func'
  appgw: '${vnet.id}/subnets/snet-appgw'
  gateway: '${vnet.id}/subnets/GatewaySubnet'
  bastion: '${vnet.id}/subnets/AzureBastionSubnet'
  dbwHost: '${vnet.id}/subnets/snet-dbw-host'
  dbwContainer: '${vnet.id}/subnets/snet-dbw-container'
  aks: '${vnet.id}/subnets/snet-aks'
  aca: '${vnet.id}/subnets/snet-aca'
}

@description('Resource ID of the VNet.')
output vnetId string = vnet.id

@description('Name of the VNet.')
output vnetName string = vnet.name

@description('Subnet resource IDs by role: vm, pe, app, func, appgw, gateway, bastion, dbwHost, dbwContainer, aks, aca.')
output subnets object = subnetIds

@description('Subnets the PaaS firewalls admit by VNet rule (vm, app, func, aks, aca); [] when serviceEndpoints is false.')
output appSubnetIds string[] = serviceEndpoints
  ? [subnetIds.vm, subnetIds.app, subnetIds.func, subnetIds.aks, subnetIds.aca]
  : []

@description('Public IP of the NAT gateway: the static egress address of the workload subnets.')
output natPublicIp string = natIp.properties.ipAddress
