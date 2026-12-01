// AKS cluster with Entra ID and Azure RBAC only (local accounts off), CNI overlay with Cilium, egress through the NAT gateway.
// Matrix row: AKS. Also creates the control-plane identity (Network Contributor on snet-aks) and grants the kubelet AcrPull.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Cluster name (aks of names()), also the DNS prefix of the API server.')
param name string

@description('Name of the control-plane user-assigned identity (idAks of names()).')
param identityName string

@description('Name of the resource group AKS creates for the nodes (rgAksNodes of names()). Fixed at creation.')
param nodeResourceGroup string

@description('Resource ID of snet-aks. Its NAT gateway carries all egress of the nodes.')
param subnetId string

@description('Pricing tier: Free, or Standard (uptime SLA).')
param skuTier string

@description('VM size of the nodes, for example Standard_D2s_v5.')
param nodeSize string

@description('Fewest nodes the autoscaler keeps.')
param minNodes int

@description('Most nodes the autoscaler adds.')
param maxNodes int

@description('Availability zones of the nodes, for example 1, 2 and 3. Empty: no zones.')
param zones string[] = []

@description('true: private API server (prod). false: public API server limited to authorizedIpRanges.')
param privateCluster bool

@description('Public API server only: allowed addresses (bare IPv4 or CIDR), including the NAT IP the nodes use. Never empty: empty means open.')
param authorizedIpRanges string[] = []

@description('Kubernetes minor version pinned by the tier file, for example 1.34. Not a patch: the patch channel moves patches forward and AKS refuses downgrades.')
param kubernetesVersion string

@description('Name of the container registry in this resource group. The kubelet identity gets AcrPull on it.')
param acrName string

@description('Microsoft Defender for Containers sensor, reporting to the app workspace.')
param defender bool

var roles = loadJsonContent('roles.json').roles

// The API server takes CIDR notation only, so a bare address becomes /32.
var authorizedRanges = [for range in authorizedIpRanges: contains(range, '/') ? range : '${range}/32']

resource controlPlane 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: identityName
  location: common.location
  tags: common.tags
}

// subnetId is /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>.
resource vnet 'Microsoft.Network/virtualNetworks@2026-01-01' existing = {
  name: split(subnetId, '/')[8]
}

resource subnet 'Microsoft.Network/virtualNetworks/subnets@2026-01-01' existing = {
  parent: vnet
  name: last(split(subnetId, '/'))
}

// AKS checks at creation that its identity may join the subnet, so this grant comes first.
resource subnetAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subnet.id, controlPlane.id, roles.NetworkContributor)
  scope: subnet
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.NetworkContributor)
    principalId: controlPlane.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'eaas-workload'
  }
}

resource cluster 'Microsoft.ContainerService/managedClusters@2026-06-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: { name: 'Base', tier: skuTier }
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${controlPlane.id}': {} } }
  properties: {
    kubernetesVersion: kubernetesVersion
    dnsPrefix: name
    nodeResourceGroup: nodeResourceGroup
    // Entra ID sign-in and Azure RBAC only: no local kubeconfig credentials.
    enableRBAC: true
    disableLocalAccounts: true
    aadProfile: { managed: true, enableAzureRBAC: true }
    agentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        type: 'VirtualMachineScaleSets'
        vmSize: nodeSize
        enableAutoScaling: true
        count: minNodes
        minCount: minNodes
        maxCount: maxNodes
        maxPods: 250 // the CNI overlay default, stated explicitly
        availabilityZones: empty(zones) ? null : zones
        vnetSubnetID: subnetId
        enableNodePublicIP: false
        tags: common.tags
      }
    ]
    // Pods and services use ranges outside every app VNet; only the nodes take addresses in snet-aks.
    networkProfile: {
      networkPlugin: 'azure'
      networkPluginMode: 'overlay'
      networkDataplane: 'cilium'
      networkPolicy: 'cilium'
      podCidr: '10.244.0.0/16'
      serviceCidr: '172.16.0.0/16'
      dnsServiceIP: '172.16.0.10'
      outboundType: 'userAssignedNATGateway'
      loadBalancerSku: 'standard'
    }
    apiServerAccessProfile: privateCluster
      ? { enablePrivateCluster: true, privateDNSZone: 'system' }
      : { authorizedIPRanges: authorizedRanges }
    autoUpgradeProfile: { upgradeChannel: 'patch', nodeOSUpgradeChannel: 'NodeImage' }
    oidcIssuerProfile: { enabled: true }
    securityProfile: {
      workloadIdentity: { enabled: true }
      imageCleaner: { enabled: true, intervalHours: 168 }
      defender: defender
        ? { logAnalyticsWorkspaceResourceId: common.workspaceId, securityMonitoring: { enabled: true } }
        : null
    }
    addonProfiles: {
      azureKeyvaultSecretsProvider: { enabled: true, config: { enableSecretRotation: 'true' } }
      azurepolicy: { enabled: true }
    }
  }
  dependsOn: [subnetAccess]
}

// Both automatic upgrades (Kubernetes patches, node images) run only on Sunday 00:00-04:00 UTC. One write at a time.
@batchSize(1)
resource maintenance 'Microsoft.ContainerService/managedClusters/maintenanceConfigurations@2026-06-01' = [
  for configName in ['aksManagedAutoUpgradeSchedule', 'aksManagedNodeOSUpgradeSchedule']: {
    parent: cluster
    name: configName
    properties: {
      maintenanceWindow: {
        schedule: { weekly: { intervalWeeks: 1, dayOfWeek: 'Sunday' } }
        durationHours: 4
        startTime: '00:00'
        utcOffset: '+00:00'
      }
    }
  }
]

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: acrName
}

// AKS creates the kubelet identity, so the assignment name uses the cluster ID (known at the start), not its object ID.
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, cluster.id, roles.AcrPull)
  scope: registry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.AcrPull)
    principalId: cluster.properties.identityProfile.kubeletidentity.objectId
    principalType: 'ServicePrincipal'
    description: 'eaas-workload'
  }
}

#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: cluster
  properties: {
    workspaceId: common.workspaceId
    logAnalyticsDestinationType: 'Dedicated'
    logs: [for category in ['kube-audit-admin', 'guard', 'cluster-autoscaler']: { category: category, enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the cluster.')
output id string = cluster.id

@description('Name of the cluster.')
output name string = cluster.name

@description('OIDC issuer URL, for the federated credentials of workload identities.')
output oidcIssuerUrl string = cluster.properties.oidcIssuerProfile.issuerURL
