// Role assignments of the PIM groups on the app resource group; the roles of each kind come from roles.json.
// Footer item: RBAC with PIM. The deploy script removes eaas-managed group assignments missing from assignmentNames.

import { groupType } from 'types.bicep'

@description('Tier and team PIM groups, each with its kind (admin or reader). Each group appears once.')
param groups groupType[]

var roleFile = loadJsonContent('roles.json')
var adminRoles = roleFile.groupKinds.admin
var readerRoles = roleFile.groupKinds.reader

// One slot per (group, role of one kind): slot i is group i / n and role i % n, where n is the size of that kind's
// role list. A slot holds [assignment] when the group has that kind and [] otherwise, so flatten() leaves exactly the
// assignments to make, with no lambda functions (PSRule cannot evaluate them reliably).
var adminSlots = [
  for i in range(0, length(groups) * length(adminRoles)): groups[i / length(adminRoles)].kind == 'admin'
    ? [{ groupId: groups[i / length(adminRoles)].id, roleId: roleFile.roles[adminRoles[i % length(adminRoles)]] }]
    : []
]
var readerSlots = [
  for i in range(0, length(groups) * length(readerRoles)): groups[i / length(readerRoles)].kind == 'reader'
    ? [{ groupId: groups[i / length(readerRoles)].id, roleId: roleFile.roles[readerRoles[i % length(readerRoles)]] }]
    : []
]
var assignments = concat(flatten(adminSlots), flatten(readerSlots))

resource groupAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for a in assignments: {
    name: guid(resourceGroup().id, a.groupId, a.roleId)
    properties: {
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', a.roleId)
      principalId: a.groupId
      principalType: 'Group'
      description: 'eaas-managed'
    }
  }
]

@description('Names of exactly the assignments above: the desired state of the deploy script\'s reconcile step.')
output assignmentNames string[] = [for (a, i) in assignments: groupAssignments[i].name]
