// Logic App (Consumption) running as the workload identity, written only once so a workflow designed in the portal survives.
// Matrix row: Logic App. Consumption has no private networking (documented exception); access control limits the callers.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Workflow name (logic of names()).')
param name string

@description('The workflow already exists (probed by the deploy script): it is not written again, so its definition survives.')
param exists bool

@description('Resource ID of the workload user-assigned identity, the workflow\'s only identity.')
param workloadIdentityId string

@description('ALLOWED_IP_RANGES entries (bare IPv4 address or CIDR) that may call the triggers and read run history. Empty means closed.')
param allowedIpRanges string[]

// Logic Apps takes x.x.x.x/x or x.x.x.x-x.x.x.x, so a bare address becomes /32.
var callers = [for range in allowedIpRanges: { addressRange: contains(range, '/') ? range : '${range}/32' }]

resource workflow 'Microsoft.Logic/workflows@2019-05-01' = if (!exists) {
  name: name
  location: common.location
  tags: common.tags
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${workloadIdentityId}': {} } }
  properties: {
    // An empty workflow: the team designs it.
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {}
      triggers: {}
      actions: {}
      outputs: {}
    }
    accessControl: {
      // An empty list means that only other Logic Apps can call the triggers.
      triggers: {
        allowedCallerIpAddresses: callers
      }
      // 0.0.0.0-0.0.0.0 hides the inputs and outputs in run history from everyone.
      contents: {
        allowedCallerIpAddresses: empty(callers) ? [{ addressRange: '0.0.0.0-0.0.0.0' }] : callers
      }
    }
  }
}

// The diagnostic setting is written on every run, also when the workflow is left alone: a skipped workflow drops out
// of the dependencies, and the scope is its resource ID either way. No second (existing) declaration of the workflow:
// Azure rejects a template that declares the same resource twice.
#disable-next-line use-recent-api-versions
resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: workflow
  properties: {
    workspaceId: common.workspaceId
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
    metrics: [{ category: 'AllMetrics', enabled: true }]
  }
}

@description('Resource ID of the workflow.')
output id string = resourceId('Microsoft.Logic/workflows', name)
