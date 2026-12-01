// The app's workload identity: one user-assigned managed identity, id-<app>-<env>.
// Footer item: Entra ID. Apps, functions and pods sign in with it; no secrets exist.

@description('Azure region of the identity.')
param location string

@description('The five mandatory tags.')
param tags object

@description('Name of the identity, id-<app>-<env>.')
param name string

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: name
  location: location
  tags: tags
}

@description('Resource ID of the identity, to attach it to apps and clusters.')
output id string = identity.id

@description('Object ID of the identity, for role assignments.')
output principalId string = identity.properties.principalId

@description('Client ID of the identity, for app settings such as AZURE_CLIENT_ID. Not a secret.')
output clientId string = identity.properties.clientId
