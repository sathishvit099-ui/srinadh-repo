// prod tier: the resource group rg-prod-<app> with the prod column of the resource matrix and the common services.
// Deployed at subscription scope by scripts/Deploy-App.ps1. Every SKU and size is set here; the rules live in the modules.
// PaaS services are reached through private endpoints and the app's own privatelink DNS zones; the exceptions are
// marked below. Power BI uses the organisation's existing Fabric capacity, so nothing is deployed for that matrix row.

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

@description('The app\'s /20 from the prod pool 10.64.0.0/12.')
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

var n = names(appName, 'prod', instanceId)
var t = tags(appName, 'prod', owner, costCenter)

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

// Private only: public network access is off, and each service gets private endpoints in snet-pe.
var net = {
  private: true
  peSubnetId: network.outputs.subnets.pe
  dnsZoneIds: dns.outputs.zoneIds
  allowedIpRanges: []
  allowedSubnetIds: []
  natIp: ''
}

// Common services: workload identity, monitoring, network and private DNS, backup, access, Key Vault.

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
    retentionDays: 90
    dailyCapGb: -1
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
    serviceEndpoints: false
    allowedIpRanges: []
    appGwFrontDoorOnly: true
    existing: existing
  }
}

module dns '../modules/private-dns.bicep' = {
  scope: rg
  name: 'dns'
  params: { tags: t, vnetId: network.outputs.vnetId }
}

// The three VMs are backed up daily at 01:00 UTC; the vault copies the backups to the paired region.
module backup '../modules/backup.bicep' = {
  scope: rg
  name: 'backup'
  params: {
    common: common
    name: n.rsv
    redundancy: 'GeoRedundant'
    dailyRetentionDays: 30
    weeklyRetentionWeeks: 12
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
  params: { common: common, network: net, name: n.kv, softDeleteDays: 90 }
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
    softDeleteDays: 30
    versioning: true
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
    autoPauseDelayMinutes: -1
    zoneRedundant: true
    backupRetentionDays: 35
    backupStorageRedundancy: 'Geo'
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
    skuName: 'Standard_D2ds_v5'
    skuTier: 'GeneralPurpose'
    storageGb: 32
    currentStorageGb: existing.?postgresStorageGb ?? 0
    highAvailability: true
    geoRedundantBackup: true
    backupRetentionDays: 35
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
    zoneRedundant: true
    backupTier: 'Continuous30Days'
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
    highAvailability: true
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
    skuName: 'Premium'
    zoneRedundant: true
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
    minNodes: 3
    maxNodes: 5
    zones: ['1', '2', '3']
    privateCluster: true
    kubernetesVersion: '1.36' // minor only; AKS ends support in June 2027, then raise it in all four tiers
    acrName: cr.outputs.name
    defender: true
  }
}

module cae '../modules/container-apps.bicep' = {
  scope: rg
  name: 'cae'
  params: {
    common: common
    name: n.cae
    infrastructureResourceGroup: n.rgCaeInfra
    subnetId: network.outputs.subnets.aca
    internal: true
    zoneRedundant: true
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

// Analytics: Data Lake, Data Factory, Databricks.

// Hierarchical namespace, so blob versioning stays off.
module dls '../modules/storage-account.bicep' = {
  scope: rg
  name: 'dls'
  params: {
    common: common
    network: net
    name: n.dls
    skuName: 'Standard_ZRS'
    isHnsEnabled: true
    peGroups: ['blob', 'dfs']
    softDeleteDays: 30
    grants: [{ principalId: identity.outputs.principalId, role: 'StorageBlobDataContributor' }]
  }
}

// The factory reaches the lake through managed private endpoints that the deploy script approves.
module adf '../modules/data-factory.bicep' = {
  scope: rg
  name: 'adf'
  params: { common: common, network: net, name: n.adf, dataLakeName: dls.outputs.name }
}

// VNet-injected clusters without public IPs; the workspace UI and API stay public (a documented exception).
module dbw '../modules/databricks.bicep' = {
  scope: rg
  name: 'dbw'
  params: {
    common: common
    name: n.dbw
    managedResourceGroupName: n.rgDbwManaged
    vnetId: network.outputs.vnetId
  }
}

// Apps behind Front Door. The apps are private; Front Door reaches them over Private Link connections that the
// deploy script approves, so the endpoint and routes come after the apps.

module afdProfile '../modules/front-door-profile.bicep' = {
  scope: rg
  name: 'afdProfile'
  params: {
    tags: t
    name: n.afd
    skuName: 'Premium_AzureFrontDoor'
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
    skuName: 'P1v3'
    capacity: 2
    zoneRedundant: true
    subnetId: network.outputs.subnets.app
    workloadIdentityId: identity.outputs.id
    workloadClientId: identity.outputs.clientId
    appInsightsName: monitoring.outputs.appInsightsName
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
    softDeleteDays: 30
    subnetId: network.outputs.subnets.func
    zoneRedundant: true
    workloadIdentityId: identity.outputs.id
    workloadClientId: identity.outputs.clientId
    appInsightsName: monitoring.outputs.appInsightsName
  }
}

// Premium WAF with the Microsoft default and bot manager rule sets and a rate limit; open to every client.
module afd '../modules/front-door.bicep' = {
  scope: rg
  name: 'afd'
  params: {
    tags: t
    location: location
    profileName: afdProfile.outputs.name
    endpointName: n.afdEndpoint
    wafPolicyName: n.afdWaf
    skuName: 'Premium_AzureFrontDoor'
    requestMessage: 'eaas-afd-${appName}-prod'
    webApp: { host: web.outputs.defaultHostName, id: web.outputs.id }
    functionApp: { host: func.outputs.defaultHostName, id: func.outputs.id }
    originHostOverride: frontDoorOriginHost
    privateLink: true
    closedWhenNoAllowList: false
    managedRules: true
  }
}

// Integration (the Consumption Logic App has no private networking: a documented exception)

module logic '../modules/logic-app.bicep' = {
  scope: rg
  name: 'logic'
  params: {
    common: common
    name: n.logic
    exists: existing.logicApp
    workloadIdentityId: identity.outputs.id
    allowedIpRanges: []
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

// Premium: private endpoints need it.
module sb '../modules/service-bus.bicep' = {
  scope: rg
  name: 'sb'
  params: {
    common: common
    network: net
    name: n.sb
    skuName: 'Premium'
    capacity: 1
    grants: [
      { principalId: identity.outputs.principalId, role: 'ServiceBusDataSender' }
      { principalId: identity.outputs.principalId, role: 'ServiceBusDataReceiver' }
    ]
  }
}

// Connectivity: Bastion for the operators, a VPN gateway without connections (the owner adds them) and an internal
// load balancer for the VMs.

module bastion '../modules/bastion.bicep' = {
  scope: rg
  name: 'bastion'
  params: {
    common: common
    name: n.bas
    publicIpName: n.pipBas
    subnetId: network.outputs.subnets.bastion
    scaleUnits: 2
  }
}

// While the gateway is created (30-45 minutes), changes to the VNet's subnets fail because a resource they reference is
// not in the Succeeded state. So it starts after the modules that write to the VNet: Bastion, the DNS zone links, AKS
// (private cluster), the Container Apps environment and its zone, Databricks and the VNet integration of the apps.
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
  dependsOn: [bastion, dns, aks, cae, dbw, web, func]
}

module lb '../modules/load-balancer.bicep' = {
  scope: rg
  name: 'lb'
  params: { common: common, name: n.lb, subnetId: network.outputs.subnets.vm, zoneRedundant: true }
}

// Virtual machines: always on, backed up, with an availability alert; Windows and Linux sit behind the load balancer.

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
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
    availabilityAlert: true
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
    image: { publisher: 'MicrosoftSQLServer', offer: 'sql2022-ws2022', sku: 'standard-gen2', version: 'latest' }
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
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
    availabilityAlert: true
  }
}

// Registers SQL Server once the VM and its agents exist (Standard edition, pay-as-you-go: licensed for production).
module sqlVm '../modules/sql-vm.bicep' = {
  scope: rg
  name: 'sqlVm'
  params: { common: common, vmName: vmSql.outputs.name, sqlImageSku: 'Standard' }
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
    backupVaultName: backup.outputs.vaultName
    backupPolicyId: backup.outputs.vmPolicyId
    availabilityAlert: true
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

@description('The Front Door ID (a GUID), for a header rule on a manually built gateway.')
output frontDoorId string = afdProfile.outputs.frontDoorId

@description('The web and function apps, whose Front Door Private Link requests the deploy script approves.')
output frontDoorPrivateLinkTargetIds string[] = [web.outputs.id, func.outputs.id]

output dataLakeId string = dls.outputs.id
output dataFactoryName string = adf.outputs.name
output databricksUrl string = 'https://${dbw.outputs.url}'

@description('Managed private endpoints of the factory to the lake, whose requests the deploy script approves.')
output dataFactoryManagedPrivateEndpointNames string[] = adf.outputs.managedPrivateEndpointNames

@description('Names of the group role assignments: the desired state of the deploy script\'s access reconcile.')
output groupAssignmentNames string[] = access.outputs.assignmentNames

@description('Names of the create-once NSGs, which the deploy script looks for on the next run.')
output nsgNames object = { appGw: n.nsgAppGw, dbw: n.nsgDbw }
