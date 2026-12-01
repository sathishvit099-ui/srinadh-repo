// Log Analytics workspace, workspace-based App Insights, the VM data collection rule and, when ALERT_EMAIL is set,
// an action group that receives every alert of the resource group. Footer items: Monitoring and Log Analytics.

import { grantType } from 'types.bicep'

@description('Azure region of the workspace, App Insights and the data collection rule.')
param location string

@description('The five mandatory tags.')
param tags object

@description('The names() object of environments/naming.bicep (uses log, appi, dcr, ag, agShort, apr, alertRh).')
param names object

@description('Days the workspace keeps data (30-730).')
param retentionDays int

@description('Daily ingestion cap in GB; -1 means no cap.')
param dailyCapGb int

@description('ALERT_EMAIL, the mailbox for the app\'s alerts. Empty: no action group, alert routing or health alert.')
param alertEmail string = ''

@description('Roles granted to managed identities on App Insights, for example MonitoringMetricsPublisher.')
param grants grantType[] = []

var roles = loadJsonContent('roles.json').roles
var withAlerts = !empty(alertEmail)
var allLogs = [{ categoryGroup: 'allLogs', enabled: true }]
var allMetrics = [{ category: 'AllMetrics', enabled: true }]

resource workspace 'Microsoft.OperationalInsights/workspaces@2026-03-01' = {
  name: names.log
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: retentionDays
    workspaceCapping: { dailyQuotaGb: dailyCapGb }
    features: {
      disableLocalAuth: true // Entra ID only: no shared-key ingestion or queries
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    // Accepted exception (no private link scope): public ingestion and query, always with an Entra ID token.
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: names.appi
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: workspace.id
    IngestionMode: 'LogAnalytics'
    DisableLocalAuth: true // senders need an Entra token and Monitoring Metrics Publisher
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
}

resource appInsightsGrants 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for g in grants: {
    name: guid(appInsights.id, g.principalId, roles[g.role])
    scope: appInsights
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles[g.role])
      principalId: g.principalId
      principalType: 'ServicePrincipal'
      description: 'eaas-workload'
    }
  }
]

// One rule for all three VMs. It has no kind, so it can hold Windows events and Linux syslog; each agent collects
// only what exists on its OS. Processor and disk counters exist on both; memory and network are listed per OS.
resource dcr 'Microsoft.Insights/dataCollectionRules@2024-03-11' = {
  name: names.dcr
  location: location
  tags: tags
  properties: {
    description: 'VM guest telemetry: Windows events, Linux syslog and performance counters.'
    dataSources: {
      windowsEventLogs: [
        {
          name: 'windowsEvents'
          streams: ['Microsoft-Event']
          xPathQueries: [
            'Application!*[System[(Level=1 or Level=2 or Level=3)]]'
            'System!*[System[(Level=1 or Level=2 or Level=3)]]'
            'Security!*[System[(band(Keywords,13510798882111488))]]' // audit success and audit failure
          ]
        }
      ]
      syslog: [
        {
          name: 'syslogAuth'
          streams: ['Microsoft-Syslog']
          facilityNames: ['auth', 'authpriv']
          logLevels: ['Info', 'Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency']
        }
        {
          name: 'syslogSystem'
          streams: ['Microsoft-Syslog']
          facilityNames: ['cron', 'daemon', 'kern', 'syslog', 'user']
          logLevels: ['Warning', 'Error', 'Critical', 'Alert', 'Emergency']
        }
      ]
      performanceCounters: [
        {
          name: 'basicCounters'
          streams: ['Microsoft-Perf']
          samplingFrequencyInSeconds: 60
          counterSpecifiers: [
            '\\Processor(*)\\% Processor Time' // Windows and Linux
            '\\LogicalDisk(*)\\% Free Space' // Windows and Linux
            '\\Memory\\% Committed Bytes In Use' // Windows
            '\\Memory\\Available Bytes' // Windows
            '\\Network Interface(*)\\Bytes Total/sec' // Windows
            '\\Memory(*)\\% Used Memory' // Linux
            '\\Memory(*)\\Available MBytes Memory' // Linux
            '\\Network(*)\\Total Bytes' // Linux
          ]
        }
      ]
    }
    destinations: {
      logAnalytics: [{ name: 'workspace', workspaceResourceId: workspace.id }]
    }
    dataFlows: [{ streams: ['Microsoft-Event', 'Microsoft-Syslog', 'Microsoft-Perf'], destinations: ['workspace'] }]
  }
}

#disable-next-line use-recent-api-versions
resource workspaceDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: workspace
  properties: { workspaceId: workspace.id, logs: allLogs, metrics: allMetrics }
}

// Metrics only: App Insights already stores its telemetry in the workspace, so allLogs would duplicate it.
#disable-next-line use-recent-api-versions
resource appInsightsDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: appInsights
  properties: { workspaceId: workspace.id, metrics: allMetrics }
}

#disable-next-line use-recent-api-versions
resource dcrDiag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: dcr
  properties: { workspaceId: workspace.id, logs: allLogs, metrics: allMetrics }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = if (withAlerts) {
  name: names.ag
  location: 'global'
  tags: tags
  properties: {
    groupShortName: names.agShort
    enabled: true
    emailReceivers: [{ name: 'email', emailAddress: alertEmail, useCommonAlertSchema: true }]
  }
}

// Adds the action group to every alert fired in the resource group: metric, activity-log and Azure Backup alerts.
resource alertRouting 'Microsoft.AlertsManagement/actionRules@2021-08-08' = if (withAlerts) {
  name: names.apr
  location: 'global'
  tags: tags
  properties: {
    description: 'Sends every alert of this resource group to ${names.ag}.'
    enabled: true
    scopes: [resourceGroup().id]
    actions: [{ actionType: 'AddActionGroups', actionGroupIds: [actionGroup.id] }]
  }
}

// Outages caused by Azure only, so a stopped or deallocated VM never pages. It has no action group of its own:
// the alert processing rule above adds it.
resource resourceHealthAlert 'Microsoft.Insights/activityLogAlerts@2026-01-01' = if (withAlerts) {
  name: names.alertRh
  location: 'global'
  tags: tags
  properties: {
    description: 'A resource of this group is unavailable or degraded because of an Azure platform event.'
    enabled: true
    scopes: [resourceGroup().id]
    condition: {
      allOf: [
        { field: 'category', equals: 'ResourceHealth' }
        {
          anyOf: [
            { field: 'properties.currentHealthStatus', equals: 'Unavailable' }
            { field: 'properties.currentHealthStatus', equals: 'Degraded' }
          ]
        }
        { field: 'properties.cause', equals: 'PlatformInitiated' }
      ]
    }
    actions: { actionGroups: [] }
  }
}

@description('Resource ID of the workspace, the target of every diagnostic setting.')
output workspaceId string = workspace.id

@description('Name of App Insights; apps read its connection string through an existing reference.')
output appInsightsName string = appInsights.name

@description('Resource ID of the VM data collection rule, associated with each VM by vm.bicep.')
output dcrId string = dcr.id
