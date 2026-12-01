// Flex Consumption (FC1) function app with its own runtime identity and Entra-only host storage; HTTPS and TLS 1.2 only.
// Matrix row: Azure Function App. Public behind access restrictions that deny by default (dev, qa, uat), private endpoint in prod.

import { commonType, networkType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType
@description('Public behind access restrictions (dev, qa, uat) or a private endpoint only (prod); also used for the host storage.')
param network networkType
@description('Flex Consumption plan name (aspFunc of names()). A Flex plan holds one app.')
param planName string
@description('Function app name (func of names()).')
param name string
@description('Runtime identity the module creates (idFunc of names()), the only writer of the host storage and code package.')
param identityName string
@description('Host storage account name (stFunc of names()): AzureWebJobsStorage and the code package container app-package.')
param storageName string
@description('Host storage replication SKU: Standard_LRS, or Standard_ZRS (required when zone-redundant).')
param storageSkuName string
@description('Days a deleted blob or container in the host storage can be restored.')
param softDeleteDays int
@description('Resource ID of snet-func (delegated to Microsoft.App/environments); all outbound traffic of the app leaves through it.')
param subnetId string
@description('Spread the app across availability zones. Azure then keeps 2 always-ready instances per function group (no scale to zero).')
param zoneRedundant bool
@description('Resource ID of the workload user-assigned identity, attached for the team\'s code.')
param workloadIdentityId string
@description('Client ID of the workload identity, set as AZURE_CLIENT_ID for DefaultAzureCredential in the team\'s code.')
param workloadClientId string
@description('Name of the app\'s Application Insights component (local authentication off).')
param appInsightsName string
@description('frontDoorId (a GUID) of the app\'s Front Door profile (uat): admits Front Door requests that carry it. Empty: no Front Door rule.')
param frontDoorId string = ''
@description('Resource ID of snet-appgw (dev, qa, uat): admits a manually built Application Gateway. Empty: no gateway rule.')
param appGatewaySubnetId string = ''

var roles = loadJsonContent('roles.json').roles
var storageSuffix = environment().suffixes.storage

// Inbound access while public (dev, qa, uat), as for the web app: site and SCM site deny by default (App Service admits all
// while a site has no rules) and allow ALLOWED_IP_RANGES (a bare address becomes /32), snet-appgw and, in uat, Front Door:
// tag AzureFrontDoor.Backend AND header X-Azure-FDID = frontDoorId (the tag alone matches every Front Door profile).
var ipRules = [
  for (range, i) in network.allowedIpRanges: {
    name: 'allow-ip-${i}'
    priority: 100 + i
    action: 'Allow'
    ipAddress: contains(range, '/') ? range : '${range}/32'
  }
]
var gatewayRule = { name: 'allow-appgw', priority: 300, action: 'Allow', vnetSubnetResourceId: appGatewaySubnetId }
var frontDoorRule = {
  name: 'allow-frontdoor'
  priority: 400
  action: 'Allow'
  tag: 'ServiceTag'
  ipAddress: 'AzureFrontDoor.Backend'
  headers: { 'x-azure-fdid': [frontDoorId] }
}
var accessRules = concat(ipRules, empty(appGatewaySubnetId) ? [] : [gatewayRule], empty(frontDoorId) ? [] : [frontDoorRule])

resource runtimeIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: identityName
  location: common.location
  tags: common.tags
}

module storage 'storage-account.bicep' = {
  name: storageName
  params: {
    common: common
    network: network
    name: storageName
    skuName: storageSkuName
    peGroups: ['blob', 'queue', 'table']
    softDeleteDays: softDeleteDays
    containers: ['app-package']
    grants: [
      { principalId: runtimeIdentity.properties.principalId, role: 'StorageBlobDataOwner' }
      { principalId: runtimeIdentity.properties.principalId, role: 'StorageQueueDataContributor' }
      { principalId: runtimeIdentity.properties.principalId, role: 'StorageTableDataContributor' }
    ]
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = { name: appInsightsName }

// Telemetry sign-in for the runtime identity. Named after its resource ID: the principal ID exists only at run time.
resource telemetryRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(appInsights.id, runtimeIdentity.id, roles.MonitoringMetricsPublisher)
  scope: appInsights
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.MonitoringMetricsPublisher)
    principalId: runtimeIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'eaas-workload'
  }
}

resource plan 'Microsoft.Web/serverfarms@2025-03-01' = {
  name: planName
  location: common.location
  tags: common.tags
  kind: 'functionapp'
  sku: { name: 'FC1', tier: 'FlexConsumption' }
  properties: { reserved: true, zoneRedundant: zoneRedundant }
}

resource site 'Microsoft.Web/sites@2025-03-01' = {
  name: name
  location: common.location
  tags: common.tags
  kind: 'functionapp,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${runtimeIdentity.id}': {}, '${workloadIdentityId}': {} } }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    clientAffinityEnabled: false
    // Unique default host name (<name>-<hash>.<region>-01.azurewebsites.net), no subdomain takeover. Set at creation only.
    autoGeneratedDomainNameLabelScope: 'TenantReuse'
    keyVaultReferenceIdentity: workloadIdentityId
    publicNetworkAccess: network.private ? 'Disabled' : 'Enabled'
    virtualNetworkSubnetId: subnetId
    // Flex takes the runtime and scale settings here and rejects the older site and worker-runtime settings for them.
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          // The module output also makes the app wait for the account, its container and the role assignments.
          value: '${storage.outputs.blobEndpoint}app-package'
          authentication: { type: 'UserAssignedIdentity', userAssignedIdentityResourceId: runtimeIdentity.id }
        }
      }
      runtime: { name: 'dotnet-isolated', version: '10.0' }
      // At most 40 instances of 2 GB: caps cost and the regional Flex quota (250 cores) that all apps share.
      scaleAndConcurrency: { maximumInstanceCount: 40, instanceMemoryMB: 2048 }
    }
    siteConfig: {
      minTlsVersion: '1.2'
      scmMinTlsVersion: '1.2'
      remoteDebuggingEnabled: false
      http20Enabled: true
      ipSecurityRestrictions: accessRules
      ipSecurityRestrictionsDefaultAction: 'Deny'
      scmIpSecurityRestrictionsUseMain: true
      scmIpSecurityRestrictionsDefaultAction: 'Deny'
      // Replaced on every deploy (settings added by hand are lost). Storage and telemetry sign in as the runtime identity.
      appSettings: [
        { name: 'AzureWebJobsStorage__credential', value: 'managedidentity' }
        { name: 'AzureWebJobsStorage__clientId', value: runtimeIdentity.properties.clientId }
        { name: 'AzureWebJobsStorage__blobServiceUri', value: 'https://${storageName}.blob.${storageSuffix}' }
        { name: 'AzureWebJobsStorage__queueServiceUri', value: 'https://${storageName}.queue.${storageSuffix}' }
        { name: 'AzureWebJobsStorage__tableServiceUri', value: 'https://${storageName}.table.${storageSuffix}' }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
        { name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING', value: 'Authorization=AAD;ClientId=${runtimeIdentity.properties.clientId}' }
        { name: 'AZURE_CLIENT_ID', value: workloadClientId }
      ]
    }
  }
}

// No FTP and no basic-auth (publishing profile) deployments: teams deploy with Entra ID.
resource ftpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2025-03-01' = {
  parent: site
  name: 'ftp'
  properties: { allow: false }
}

// App Service applies one change to a site at a time, so the site's own writes run one after another.
resource scmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2025-03-01' = {
  parent: site
  name: 'scm'
  properties: { allow: false }
  dependsOn: [ftpPolicy]
}

module endpoint 'private-endpoint.bicep' = if (network.private) {
  name: 'pep-${name}-sites'
  params: {
    common: common
    targetName: name
    targetId: site.id
    groupId: 'sites'
    subnetId: network.peSubnetId
    zoneIds: [network.dnsZoneIds.?sites]
  }
  dependsOn: [scmPolicy]
}

#disable-next-line use-recent-api-versions
resource siteDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: site
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

// The plan has metrics only.
#disable-next-line use-recent-api-versions
resource planDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: plan
  properties: {
    workspaceId: common.workspaceId
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the function app (the Front Door Private Link target in prod).')
output id string = site.id

@description('Name of the function app.')
output name string = site.name

@description('Unique default host name of the function app, the Front Door origin host.')
output defaultHostName string = site.properties.defaultHostName
