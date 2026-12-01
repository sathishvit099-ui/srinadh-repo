// Azure Databricks workspace (premium), VNet-injected into the app VNet's two Databricks subnets (both use nsg-dbw).
// Matrix row: Azure Databricks (prod). Cluster nodes get no public IP; the workspace UI and API stay public (exception).

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Workspace name, dbw-<app>-<env>.')
param name string

@description('Resource group Databricks creates for the workspace\'s managed resources, rg-<env>-<app>-dbw-managed. Fixed at creation.')
param managedResourceGroupName string

@description('Resource ID of the app VNet. VNet injection is fixed at creation.')
param vnetId string

@description('Host (public) subnet, delegated to Microsoft.Databricks/workspaces.')
param hostSubnetName string = 'snet-dbw-host'

@description('Container (private) subnet, delegated to Microsoft.Databricks/workspaces.')
param containerSubnetName string = 'snet-dbw-container'

resource workspace 'Microsoft.Databricks/workspaces@2026-01-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: { name: 'premium' }
  properties: {
    computeMode: 'Hybrid' // classic clusters in the app VNet; Serverless mode does not allow VNet injection
    managedResourceGroupId: subscriptionResourceId('Microsoft.Resources/resourceGroups', managedResourceGroupName)
    // Documented exception: the UI and REST API are public. Private Link would need publicNetworkAccess Disabled,
    // requiredNsgRules NoAzureDatabricksRules and the databricks_ui_api private endpoint.
    publicNetworkAccess: 'Enabled'
    requiredNsgRules: 'AllRules' // Databricks maintains its rules on nsg-dbw
    defaultCatalog: { initialType: 'UnityCatalog' }
    parameters: {
      customVirtualNetworkId: { value: vnetId }
      customPublicSubnetName: { value: hostSubnetName }
      customPrivateSubnetName: { value: containerSubnetName }
      enableNoPublicIp: { value: true } // secure cluster connectivity; egress through the NAT gateway
    }
  }
}

// Logs only: the workspace has no exportable metrics.
#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: workspace
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
  }
}

@description('Resource ID of the workspace.')
output id string = workspace.id

@description('Workspace URL host name, adb-<workspace id>.<n>.azuredatabricks.net (no scheme).')
output url string = workspace.properties.workspaceUrl
