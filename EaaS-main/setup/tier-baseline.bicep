// Tier subscription baseline, deployed once per tier by the owner through setup/Initialize-Tier.ps1 (never by the pipeline).
// Footer items: Entra ID (deploy identity), RBAC with PIM (its roles), Azure Policies, Monitoring and Log Analytics.
// A sandbox subscription that hosts several tiers gets it without the policy assignments and Defender plans.
targetScope = 'subscription'

// @allowed, not a type: user-defined types switch Bicep to languageVersion 2.0, which rejects the inline templates below.
@description('Tier of this baseline. A dedicated subscription hosts one tier, a sandbox subscription several.')
@allowed(['dev', 'qa', 'uat', 'prod'])
param tier string

@description('Region of the platform resources; with assignPolicies also the only region the location policies allow.')
param location string

@description('OIDC subject of the GitHub environment: repo:<owner>@<ownerId>/<repo>@<repoId>:environment:<tier>.')
param oidcSubject string

@description('Mailbox for the tamper alerts; empty = no action group and no alerts.')
param alertEmail string = ''

@description('Assign the policies of policies.json. False in a sandbox: each tier\'s Deny policies would apply to every tier there.')
param assignPolicies bool = true

@description('Turn on the Defender for Cloud plans. False in a sandbox: the plans cost money.')
param enableDefender bool = true

var tags = {
  Environment: tier
  ManagedBy: 'EaaS-setup'
}
var platformRgName = 'rg-${tier}-eaas-platform'
var identityName = 'id-eaas-deploy-${tier}'
var workspaceName = 'log-${tier}-eaas-platform'
var actionGroupName = 'ag-${tier}-eaas-platform'
var workspaceId = resourceId(subscription().subscriptionId, platformRgName, 'Microsoft.OperationalInsights/workspaces', workspaceName)
var actionGroupId = resourceId(subscription().subscriptionId, platformRgName, 'Microsoft.Insights/actionGroups', actionGroupName)

// Role IDs come from modules/roles.json. RBAC Administrator is not in that file on purpose: the pipeline may never grant it.
var roleFile = loadJsonContent('../modules/roles.json')
var rbacAdministratorRoleId = 'f58310d9-a9f6-439a-9e8d-f62e7b41a168'
var groupRoleIds = [for role in concat(roleFile.groupKinds.admin, roleFile.groupKinds.reader): roleFile.roles[role]]
var spRoleIds = [for role in roleFile.servicePrincipalRoles: roleFile.roles[role]]

// A role taken out of groupKinds goes to retiredGroupRoles (its ID stays in "roles"). It can no longer be assigned, but
// its group grants can still be deleted, so the access reconcile of the next deploy removes them instead of failing.
var retiredGroupRoleIds = [for role in roleFile.retiredGroupRoles: roleFile.roles[role]]
var groupDeleteRoleIds = union(groupRoleIds, retiredGroupRoleIds)

// What the deploy identity may assign and remove: the roles of roles.json, to groups or to service principals other than
// itself. The four placeholders are filled in below.
var conditionTemplate = '''
(
 (!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'}))
 OR
 (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {GROUP_ROLES}
  AND @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'Group'})
 OR
 (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {SP_ROLES}
  AND @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}
  AND @Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAllValues:GuidNotEquals {DEPLOY_PRINCIPAL_ID})
)
AND
(
 (!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'}))
 OR
 (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {GROUP_DELETE_ROLES}
  AND @Resource[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'Group'})
 OR
 (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {SP_ROLES}
  AND @Resource[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'})
)'''
// Stored on one line: every line break, with the indentation after it, becomes a single space.
var conditionLf = replace(conditionTemplate, '\r', '')
var conditionLine = replace(replace(replace(conditionLf, '\n  ', ' '), '\n ', ' '), '\n', ' ')
var conditionWithDeleteRoles = replace(conditionLine, 'GROUP_DELETE_ROLES', join(groupDeleteRoleIds, ', '))
var conditionWithRoles = replace(replace(conditionWithDeleteRoles, 'GROUP_ROLES', join(groupRoleIds, ', ')), 'SP_ROLES', join(spRoleIds, ', '))

// setup/policies.json; "<location>" in it stands for the location parameter.
var policies = json(replace(loadTextContent('policies.json'), '<location>', location))

// Defender for SQL in every tier, the full plan set in uat and prod. Foundational CSPM stays free.
var sqlPlans = ['SqlServers', 'SqlServerVirtualMachines']
var morePlans = ['VirtualMachines', 'StorageAccounts', 'KeyVaults', 'Containers', 'AppServices', 'OpenSourceRelationalDatabases', 'CosmosDbs', 'Arm']
var defenderPlans = tier == 'uat' || tier == 'prod' ? concat(sqlPlans, morePlans) : sqlPlans

// Operations that weaken the controls or open a new way in; the deploy identity can perform some of them (tamper
// detection). A federated credential on any managed identity is a new sign-in path; no app deploy writes one.
var tamperOperations = [
  'Microsoft.Insights/diagnosticSettings/delete'
  'Microsoft.Authorization/policyAssignments/delete'
  'Microsoft.Authorization/policyExemptions/write'
  'Microsoft.Authorization/locks/delete'
  'Microsoft.Security/pricings/write'
  'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write'
]
var tamperConditions = [for operation in tamperOperations: { field: 'operationName', equals: operation }]

// The activity-log export below. A write to it can switch it off without deleting it. Every app deploy writes other
// diagnostic settings, so its alert matches this one setting by resource ID (alert conditions ignore case).
var activityLogSettingId = subscriptionResourceId('Microsoft.Insights/diagnosticSettings', 'eaas-activity-log-${tier}')

// Subscription activity-log categories exported to the platform workspace.
var activityLogCategories = ['Administrative', 'Security', 'Policy', 'Alert', 'ServiceHealth', 'ResourceHealth']

// The resources inside the platform RG, as a plain template. Its values are filled in here, before the deployment
// starts, so it reaches Azure without expressions.
var platformTemplate = {
  '$schema': 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
  contentVersion: '1.0.0.0'
  resources: [
    {
      type: 'Microsoft.ManagedIdentity/userAssignedIdentities'
      apiVersion: '2024-11-30'
      name: identityName
      location: location
      tags: tags
    }
    {
      // The only credential: tokens of the GitHub environment named like the tier.
      type: 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials'
      apiVersion: '2024-11-30'
      name: '${identityName}/github-${tier}'
      dependsOn: [identityName]
      properties: {
        issuer: 'https://token.actions.githubusercontent.com'
        subject: oidcSubject
        audiences: ['api://AzureADTokenExchange']
      }
    }
    {
      type: 'Microsoft.OperationalInsights/workspaces'
      apiVersion: '2026-03-01'
      name: workspaceName
      location: location
      tags: tags
      properties: {
        sku: { name: 'PerGB2018' }
        retentionInDays: tier == 'prod' ? 365 : 90
        features: { disableLocalAuth: true }
      }
    }
    {
      // The workspace's own audit (who queried it) goes to the workspace.
      type: 'Microsoft.Insights/diagnosticSettings'
      apiVersion: '2021-05-01-preview'
      name: 'diag'
      scope: workspaceId
      dependsOn: [workspaceName]
      properties: {
        workspaceId: workspaceId
        logs: [{ categoryGroup: 'allLogs', enabled: true }]
        metrics: [{ category: 'AllMetrics', enabled: true }]
      }
    }
    {
      condition: !empty(alertEmail)
      type: 'Microsoft.Insights/actionGroups'
      apiVersion: '2023-01-01'
      name: actionGroupName
      location: 'global'
      tags: tags
      properties: {
        groupShortName: 'eaas-${tier}'
        enabled: true
        emailReceivers: [{ name: 'platform-owner', emailAddress: alertEmail, useCommonAlertSchema: true }]
      }
    }
    {
      condition: !empty(alertEmail)
      type: 'Microsoft.Insights/activityLogAlerts'
      apiVersion: '2026-01-01'
      name: 'alert-${tier}-eaas-tamper'
      location: 'global'
      tags: tags
      dependsOn: [actionGroupName]
      properties: {
        description: 'Tamper detection: a diagnostic setting, policy assignment or lock deleted, or an exemption, Defender plan or federated credential written.'
        enabled: true
        scopes: [subscription().id]
        condition: {
          allOf: [
            { field: 'category', equals: 'Administrative' }
            { anyOf: tamperConditions }
          ]
        }
        actions: {
          actionGroups: [{ actionGroupId: actionGroupId }]
        }
      }
    }
    {
      condition: !empty(alertEmail)
      type: 'Microsoft.Insights/activityLogAlerts'
      apiVersion: '2026-01-01'
      name: 'alert-${tier}-eaas-activity-log'
      location: 'global'
      tags: tags
      dependsOn: [actionGroupName]
      properties: {
        description: 'Tamper detection: the subscription activity-log export eaas-activity-log-${tier} was written.'
        enabled: true
        scopes: [subscription().id]
        condition: {
          allOf: [
            { field: 'category', equals: 'Administrative' }
            { field: 'operationName', equals: 'Microsoft.Insights/diagnosticSettings/write' }
            { field: 'resourceId', equals: activityLogSettingId }
          ]
        }
        actions: {
          actionGroups: [{ actionGroupId: actionGroupId }]
        }
      }
    }
  ]
}

resource platformRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: platformRgName
  location: location
  tags: tags
}

// A subscription-scope file reaches a resource group only through a deployment, and setup is a single file. The deployment
// into the platform RG sits inside a subscription-level one, which the role assignments and the activity-log setting can
// wait for (Bicep identifies a raw deployment by its subscription-level ID).
#disable-next-line no-deployments-resources
resource platform 'Microsoft.Resources/deployments@2026-06-01' = {
  name: 'eaas-platform-${tier}'
  location: location
  properties: {
    mode: 'Incremental'
    expressionEvaluationOptions: { scope: 'outer' }
    template: {
      '$schema': 'https://schema.management.azure.com/schemas/2018-05-01/subscriptionDeploymentTemplate.json#'
      contentVersion: '1.0.0.0'
      resources: [
        {
          type: 'Microsoft.Resources/deployments'
          apiVersion: '2026-06-01'
          name: 'eaas-platform-${tier}'
          resourceGroup: platformRg.name
          properties: {
            mode: 'Incremental'
            template: platformTemplate
          }
        }
      ]
    }
  }
}

// The identity the platform deployment creates; read only after it finished.
resource deployIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  scope: platformRg
  name: identityName
}

// Subscription scope: the app RGs are created in the same run, so the rights must come from above them.
resource contributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, deployIdentity.id, roleFile.roles.Contributor)
  dependsOn: [platform]
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleFile.roles.Contributor)
    principalId: deployIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'eaas-setup'
  }
}

resource rbacAdministrator 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, deployIdentity.id, rbacAdministratorRoleId)
  dependsOn: [platform]
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', rbacAdministratorRoleId)
    principalId: deployIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    description: 'eaas-setup'
    condition: replace(conditionWithRoles, 'DEPLOY_PRINCIPAL_ID', deployIdentity.properties.principalId)
    conditionVersion: '2.0'
  }
}

// Built-in policies of policies.json: Deny where every EaaS template complies, Audit otherwise. A tier missing from an
// entry's "effect" gets no assignment.
resource policyAssignments 'Microsoft.Authorization/policyAssignments@2026-07-01' = [for p in policies: if (assignPolicies && contains(p.effect, tier)) {
  name: p.name
  properties: {
    displayName: p.name
    description: 'EaaS setup (setup/policies.json)'
    policyDefinitionId: tenantResourceId('Microsoft.Authorization/policyDefinitions', p.id)
    enforcementMode: 'Default'
    // A built-in with a fixed effect has no effect parameter.
    parameters: union(
      p.?fixedEffect == true ? {} : { effect: { value: p.effect[?tier] } },
      p.?parameters ?? {}
    )
  }
}]

// One plan at a time: parallel writes to the subscription's Defender plans can conflict.
@batchSize(1)
resource defender 'Microsoft.Security/pricings@2026-07-01' = [for plan in defenderPlans: if (enableDefender) {
  name: plan
  properties: plan == 'VirtualMachines' ? { pricingTier: 'Standard', subPlan: 'P1' } : { pricingTier: 'Standard' }
}]

// The activity log outlives app destroys and the 90-day run logs. One setting per tier, so the tiers of a sandbox
// subscription each keep their own copy (a subscription allows five settings).
#disable-next-line use-recent-api-versions
resource activityLog 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'eaas-activity-log-${tier}'
  dependsOn: [platform]
  properties: {
    workspaceId: workspaceId
    logs: [for category in activityLogCategories: { category: category, enabled: true }]
  }
}

@description('Client ID of the deploy identity: the GitHub environment variable AZURE_CLIENT_ID.')
output deployClientId string = deployIdentity.properties.clientId

@description('Object ID of the deploy identity: the principal the RBAC Administrator condition excludes.')
output deployPrincipalId string = deployIdentity.properties.principalId
