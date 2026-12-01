// uat tier: the resource group rg-uat-<app> with the uat column of the resource matrix and the common services.
// Deployed at subscription scope by scripts/Deploy-App.ps1. Every SKU and size is set here; the rules live in the modules.

targetScope = 'subscription'

import { names, tags } from 'naming.bicep'
import { entraAdminType, existingType } from '../modules/types.bicep'

@description('App name: 2-10 lower-case letters or digits, starting with a letter.')
param appName string

@description('Owning team (tag Owner).')
param owner string

@description('Cost center (tag CostCenter).')
param costCenter string

@description('The app\'s 4-hex instance ID, kept in the resource group tag EaasInstance.')
param instanceId string

@description('The app\'s /20 from the uat pool 10.48.0.0/12.')
param addressPrefix string

@description('Azure region of every resource (AZURE_LOCATION).')
param location string

@description('Entra admin of the Azure SQL and PostgreSQL servers (DB_ADMIN_OBJECT_ID, DB_ADMIN_NAME, DB_ADMIN_TYPE).')
param dbAdmin entraAdminType

@description('Tier PIM admin group (PIM_ADMIN_GROUP_ID). Empty: none.')
param tierAdminGroupId string = ''

@description('Tier PIM reader group (PIM_READER_GROUP_ID). Empty: none.')
param tierReaderGroupId string = ''

@description('The team\'s own admin group for this app. Empty: none.')
param teamAdminGroupId string = ''

@description('The team\'s own reader group for this app. Empty: none.')
param teamReaderGroupId string = ''

@description('ALLOWED_IP_RANGES: public IPv4 addresses or CIDR ranges that may reach the app\'s endpoints. Empty: closed.')
param allowedIpRanges string[] = []

@description('ALERT_EMAIL: mailbox for the app\'s alerts. Empty: no alerts are sent.')
param alertEmail string = ''

@description('Host name of a manually built Application Gateway that Front Door sends all traffic to. Empty: the apps.')
param frontDoorOriginHost string = ''

@description('What the deploy script found in the resource group: those resources are referenced, not written again.')
param existing existingType

@description('Local administrator of the VMs, for break-glass only (people sign in with Entra ID).')
param vmAdminUsername string = 'azureadmin'

@description('Password of a new Windows VM, stored in the Key Vault. Empty when the VM exists.')
@secure()
param vmWinPassword string = ''

@description('Password of a new SQL VM, stored in the Key Vault. Empty when the VM exists.')
@secure()
param vmSqlPassword string = ''

@description('SSH private key of a new Linux VM, stored in the Key Vault. Empty when the VM exists.')
@secure()
param vmLnxSshPrivateKey string = ''

@description('SSH public key of the Linux VM: the stored one, or the one made for a new VM.')
param vmLnxSshPublicKey string

var n = names(appName, 'uat', instanceId)
var t = tags(appName, 'uat', owner, costCenter)

// PIM groups that get roles on the resource group: the tier groups and the team's groups that are set.
// The deploy script checks that they are distinct (a duplicate would give two assignments the same name).
var adminGroupIds = concat(empty(tierAdminGroupId) ? [] : [tierAdminGroupId], empty(teamAdminGroupId) ? [] : [teamAdminGroupId])
var readerGroupIds = concat(empty(tierReaderGroupId) ? [] : [tierReaderGroupId], empty(teamReaderGroupId) ? [] : [teamReaderGroupId])
var adminGroups = [for id in adminGroupIds: { id: id, kind: 'admin' }]
var readerGroups = [for id in readerGroupIds: { id: id, kind: 'reader' }]

// The tags after the first five are the request record that later runs and the destroy workflow read.
resource rg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: n.rg
  location: location
  tags: union(t, {
    EaasInstance: instanceId
    EaasAddressPrefix: addressPrefix
    EaasTeamAdminGroup: teamAdminGroupId
    EaasTeamReaderGroup: teamReaderGroupId
    EaasOriginHost: frontDoorOriginHost
    EaasState: 'Active'
  })
}

var common = { location: location, tags: t, workspaceId: monitoring.outputs.workspaceId }

// Public endpoints behind firewalls that deny by default: only the app subnets, the NAT IP and ALLOWED_IP_RANGES get in.
var net = {
  private: false
  peSubnetId: ''
  dnsZoneIds: {}
  allowedIpRanges: allowedIpRanges
  allowedSubnetIds: network.outputs.appSubnetIds
  natIp: network.outputs.natPublicIp
}

// The vault also admits snet-appgw, so a manually built Application Gateway can read its certificate there.
var netKv = union(net, { allowedSubnetIds: concat(network.outputs.appSubnetIds, [network.outputs.subnets.appgw]) })

// Common services: workload identity, monitoring, network, backup, access, Key Vault.

module identity '../modules/identity.bicep' = {
  scope: rg
  name: 'identity'
  params: { location: location, tags: t, name: n.idWorkload }
}

module monitoring '../modules/monitoring.bicep' = {
  scope: rg
  name: 'monitoring'
  params: {
    location: location
    tags: t
    names: n
    retentionDays: 30
    dailyCapGb: 5
    alertEmail: alertEmail
    grants: [{ principalId: identity.outputs.principalId, role: 'MonitoringMetricsPublisher' }]
  }
}

module network '../modules/network.bicep' = {
  scope: rg
  name: 'network'
  params: {
    common: common
    names: n
    addressPrefix: addressPrefix
    serviceEndpoints: true
    allowedIpRanges: allowedIpRanges
    appGwFrontDoorOnly: true
    existing: existing
  }
}

// The three VMs are backed up daily at 01:00 UTC.
module backup '../modules/backup.bicep' = {
  scope: rg
  name: 'backup'
  params: {
    common: common
    name: n.rsv
    redundancy: 'LocallyRedundant'
    dailyRetentionDays: 14
    instantRestoreDays: 2
    restorePointRgPrefix: n.rpPrefix
  }
}

module access '../modules/access.bicep' = {
  scope: rg
  name: 'access'
  params: { groups: concat(adminGroups, readerGroups) }
}

module kv '../modules/key-vault.bicep' = {
  scope: rg
  name: 'kv'
  params: { common: common, network: netKv, name: n.kv, softDeleteDays: 7 }
}

// Data

module st '../modules/storage-account.bicep' = {
  scope: rg
  name: 'st'
  params: {
    common: common
    network: net
    name: n.st
    skuName: 'Standard_ZRS'
    softDeleteDays: 7
    grants: [{ principalId: identity.outputs.principalId, role: 'StorageBlobDataContributor' }]
  }
}

module sql '../modules/sql-database.bicep' = {
  scope: rg
  name: 'sql'
  params: {
    common: common
    network: net
    name: n.sql
    databaseName: n.sqlDb
    skuName: 'GP_S_Gen5_2'
    autoPauseDelayMinutes: 60
    zoneRedundant: false
    backupRetentionDays: 7
    backupStorageRedundancy: 'Local'
    entraAdmin: dbAdmin
  }
}

module psql '../modules/postgresql.bicep' = {
  scope: rg
  name: 'psql'
  params: {
    common: common
    network: net
    name: n.psql
    skuName: 'Standard_B2s'
    skuTier: 'Burstable'
    storageGb: 32
    currentStorageGb: existing.?postgresStorageGb ?? 0
    highAvailability: false
    geoRedundantBackup: false
    backupRetentionDays: 7
    entraAdmin: dbAdmin
  }
}

module cosmos '../modules/cosmos-db.bicep' = {
  scope: rg
  name: 'cosmos'
  params: {
    common: common
    network: net
    name: n.cosmos
    zoneRedundant: false
    backupTier: 'Continuous7Days'
    dataContributorIds: concat([identity.outputs.principalId], adminGroupIds)
  }
}

module redis '../modules/redis.bicep' = {
  scope: rg
  name: 'redis'
  params: {
    common: common
    network: net
    name: n.redis
    skuName: 'Balanced_B1'
    highAvailability: false
    accessPrincipalIds: [identity.outputs.principalId]
  }
}

// Containers

module cr '../modules/container-registry.bicep' = {
  scope: rg
  name: 'cr'
  params: {
    common: common
    network: net
    name: n.cr
    skuName: 'Standard'
    grants: [{ principalId: identity.outputs.principalId, role: 'AcrPull' }]
  }
}

module aks '../modules/aks.bicep' = {
  scope: rg
  name: 'aks'
  params: {
    common: common
    name: n.aks
    identityName: n.idAks
    nodeResourceGroup: n.rgAksNodes
    subnetId: network.outputs.subnets.aks
    skuTier: 'Standard'
    nodeSize: 'Standard_D2s_v5'
    minNodes: 2
    maxNodes: 3
    privateCluster: false
    // The nodes' NAT IP and ALLOWED_IP_RANGES; the list is never empty, because an empty list would mean open.
    authorizedIpRanges: concat([network.outputs.natPublicIp], allowedIpRanges)
    kubernetesVersion: '1.36' // minor only; AKS ends support in June 2027, then raise it in all four tiers
    acrName: cr.outputs.name
    defender: true
  }
}

// Internal, like prod: no NSG can filter the public ingress of an external environment, so apps are reached from the
// VNet only, for example through the manual Application Gateway in snet-appgw (Front Door Standard has no Private Link).
module cae '../modules/container-apps.bicep' = {
  scope: rg
  name: 'cae'
  params: {
    common: common
    name: n.cae
    infrastructureResourceGroup: n.rgCaeInfra
    subnetId: network.outputs.subnets.aca
    internal: true
    zoneRedundant: false
    vnetId: network.outputs.vnetId
  }
}

// Azure OpenAI

module oai '../modules/openai.bicep' = {
  scope: rg
  name: 'oai'
  params: {
    common: common
    network: net
    name: n.oai
    deployments: [
      { name: 'chat', model: 'gpt-5.4-mini', version: '2026-03-17', sku: 'GlobalStandard', capacity: 10 }
      { name: 'embeddings', model: 'text-embedding-3-small', version: '1', sku: 'GlobalStandard', capacity: 10 }
    ]
    grants: [{ principalId: identity.outputs.principalId, role: 'CognitiveServicesOpenAIUser' }]
  }
}

// Apps behind Front Door. The profile comes first, because the apps admit only requests that carry its Front Door ID;
// the endpoint and routes come last, because they need the apps' host names.

module afdProfile '../modules/front-door-profile.bicep' = {
  scope: rg
  name: 'afdProfile'
  params: {
    tags: t
    name: n.afd
    skuName: 'Standard_AzureFrontDoor'
    workspaceId: monitoring.outputs.workspaceId
  }
}

module web '../modules/app-service.bicep' = {
  scope: rg
  name: 'web'
  params: {
    common: common
    network: net
    planName: n.asp
    name: n.app
    skuName: 'P0v3'
    capacity: 1
    zoneRedundant: false
    subnetId: network.outputs.subnets.app
    workloadIdentityId: identity.outputs.id
    workloadClientId: identity.outputs.clientId
    appInsightsName: monitoring.outputs.appInsightsName
    frontDoorId: afdProfile.outputs.frontDoorId
    appGatewaySubnetId: network.outputs.subnets.appgw
  }
}

module func '../modules/function-app.bicep' = {
  scope: rg
  name: 'func'
  params: {
    common: common
    network: net
    planName: n.aspFunc
    name: n.func
    identityName: n.idFunc
    storageName: n.stFunc
    storageSkuName: 'Standard_ZRS'
    softDeleteDays: 7
    subnetId: network.outputs.subnets.func
    zoneRedundant: false
    workloadIdentityId: identity.outputs.id
    workloadClientId: identity.outputs.clientId
    appInsightsName: monitoring.outputs.appInsightsName
    frontDoorId: afdProfile.outputs.frontDoorId
    appGatewaySubnetId: network.outputs.subnets.appgw
  }
}

// Standard WAF with custom rules: only ALLOWED_IP_RANGES get through, and nobody while the list is empty.
module afd '../modules/front-door.bicep' = {
  scope: rg
  name: 'afd'
  params: {
    tags: t
    location: location
    profileName: afdProfile.outputs.name
    endpointName: n.afdEndpoint
    wafPolicyName: n.afdWaf
    skuName: 'Standard_AzureFrontDoor'
    requestMessage: 'eaas-afd-${appName}-uat'
    webApp: { host: web.outputs.defaultHostName, id: web.outputs.id }
    functionApp: { host: func.outputs.defaultHostName, id: func.outputs.id }
    originHostOverride: frontDoorOriginHost
    privateLink: false
    allowedIpRanges: allowedIpRanges
    closedWhenNoAllowList: true
    managedRules: false
  }
}

// Integration

module logic '../modules/logic-app.bicep' = {
  scope: rg
  name: 'logic'
  params: {
    common: common
    name: n.logic
    exists: existing.logicApp
    workloadIdentityId: identity.outputs.id
    allowedIpRanges: allowedIpRanges
  }
}

module evgt '../modules/event-grid.bicep' = {
  scope: rg
  name: 'evgt'
  params: {
    common: common
    network: net
    name: n.evgt
    grants: [{ principalId: identity.outputs.principalId, role: 'EventGridDataSender' }]
  }
}

module sb '../modules/service-bus.bicep' = {
  scope: rg
  name: 'sb'
  params: {
    common: common
    network: net
    name: n.sb
    skuName: 'Standard'
    grants: [
      { principalId: identity.outputs.principalId, role: 'ServiceBusDataSender' }
      { principalId: identity.outputs.principalId, role: 'ServiceBusDataReceiver' }
    ]
  }
}

// Connectivity: a VPN gateway without connections (the owner adds them) and an internal load balancer for the VMs.

// While the gateway is created (30-45 minutes), changes to the VNet's subnets fail because a resource they reference is
// not in the Succeeded state. So it starts after the modules that write to subnets: AKS, the Container Apps environment
// and the VNet integration of the web and function apps.
module vpn '../modules/vpn-gateway.bicep' = {
  scope: rg
  name: 'vpn'
  params: {
    common: common
    name: n.vgw
    publicIpName: n.pipVgw
    subnetId: network.outputs.subnets.gateway
    skuName: 'VpnGw1AZ'
  }
  dependsOn: [aks, cae, web, func]
}

module lb '../modules/load-balancer.bicep' = {
  scope: rg
  name: 'lb'
  params: { common: common, name: n.lb, subnetId: network.outputs.subnets.vm, zoneRedundant: false }
}

// Virtual machines: shut down daily at 19:00 UTC and backed up; Windows and Linux sit behind the load balancer.

module vmWin '../modules/vm.bicep' = {
  scope: rg
  name: 'vmWin'
  params: {
    common: common
    name: n.vmWin
    computerName: n.hostWin
    role: 'win'
    size: 'Standard_D2s_v5'
    osDiskSku: 'Premium_LRS'
    image: { publisher: 'MicrosoftWindowsServer', offer: 'WindowsServer', sku: '2025-datacenter-azure-edition', version: 'latest' }
    subnetId: network.outputs.subnets.vm
    adminUsername: vmAdminUsername
    adminPassword: vmWinPassword
    keyVaultName: kv.outputs.name
    secretName: 'vm-win-admin-password'
    dcrId: monitoring.outputs.dcrId
    loadBalancerPoolId: lb.outputs.backendPoolId
    autoShutdownTime: '1900'
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
  }
}

module vmSql '../modules/vm.bicep' = {
  scope: rg
  name: 'vmSql'
  params: {
    common: common
    name: n.vmSql
    computerName: n.hostSql
    role: 'sql'
    size: 'Standard_E2s_v5'
    osDiskSku: 'Premium_LRS'
    image: { publisher: 'MicrosoftSQLServer', offer: 'sql2022-ws2022', sku: 'sqldev-gen2', version: 'latest' }
    // sql-vm.bicep puts data on LUN 0, the log on LUN 1 and tempdb on LUN 2.
    dataDisks: [
      { lun: 0, sizeGb: 128, caching: 'ReadOnly' }
      { lun: 1, sizeGb: 64, caching: 'None' }
      { lun: 2, sizeGb: 64, caching: 'ReadOnly' }
    ]
    subnetId: network.outputs.subnets.vm
    adminUsername: vmAdminUsername
    adminPassword: vmSqlPassword
    keyVaultName: kv.outputs.name
    secretName: 'vm-sql-admin-password'
    dcrId: monitoring.outputs.dcrId
    autoShutdownTime: '1900'
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
  }
}

// Registers SQL Server once the VM and its agents exist (Developer edition: not licensed for production).
module sqlVm '../modules/sql-vm.bicep' = {
  scope: rg
  name: 'sqlVm'
  params: { common: common, vmName: vmSql.outputs.name, sqlImageSku: 'Developer' }
}

module vmLnx '../modules/vm.bicep' = {
  scope: rg
  name: 'vmLnx'
  params: {
    common: common
    name: n.vmLnx
    computerName: n.hostLnx
    role: 'lnx'
    size: 'Standard_D2s_v5'
    osDiskSku: 'Premium_LRS'
    image: { publisher: 'Canonical', offer: 'ubuntu-24_04-lts', sku: 'server', version: 'latest' }
    subnetId: network.outputs.subnets.vm
    adminUsername: vmAdminUsername
    sshPrivateKey: vmLnxSshPrivateKey
    sshPublicKey: vmLnxSshPublicKey
    sshKeyName: n.sshKey
    keyVaultName: kv.outputs.name
    secretName: 'vm-lnx-ssh-private-key'
    dcrId: monitoring.outputs.dcrId
    loadBalancerPoolId: lb.outputs.backendPoolId
    autoShutdownTime: '1900'
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
  }
}

// Outputs for the deploy script and its job summary. Never a secret.

output resourceGroupName string = rg.name
output keyVaultName string = kv.outputs.name
output natPublicIp string = network.outputs.natPublicIp
output webAppHostName string = web.outputs.defaultHostName
output functionAppHostName string = func.outputs.defaultHostName
output containerRegistryLoginServer string = cr.outputs.loginServer
output aksName string = aks.outputs.name
output containerAppsDefaultDomain string = cae.outputs.defaultDomain
output sqlServerFqdn string = sql.outputs.fqdn
output postgresFqdn string = psql.outputs.fqdn
output cosmosEndpoint string = cosmos.outputs.endpoint
output redisHostName string = redis.outputs.hostName
output serviceBusEndpoint string = sb.outputs.endpoint
output eventGridEndpoint string = evgt.outputs.endpoint
output openAiEndpoint string = oai.outputs.endpoint
output frontDoorHostName string = afd.outputs.endpointHostName

@description('The Front Door ID (a GUID) that the apps require in the X-Azure-FDID header; also for a manual gateway rule.')
output frontDoorId string = afdProfile.outputs.frontDoorId

@description('Names of the group role assignments: the desired state of the deploy script\'s access reconcile.')
output groupAssignmentNames string[] = access.outputs.assignmentNames

@description('Names of the create-once NSGs, which the deploy script looks for on the next run.')
output nsgNames object = { appGw: n.nsgAppGw, dbw: n.nsgDbw }
