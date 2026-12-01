// Shared parameter types for every module and tier file. Deploys nothing.
// A module imports only the types it uses, so the linter reports no unused imports.

@export()
@description('Values every resource module needs.')
type commonType = {
  @description('Azure region of the resource (the AZURE_LOCATION tier variable). Never hard-coded.')
  location: string

  @description('The five mandatory tags built by tags() in environments/naming.bicep.')
  tags: object

  @description('Resource ID of the app\'s Log Analytics workspace, the target of every diagnostic setting.')
  workspaceId: string
}

@export()
@description('How a PaaS module exposes its endpoint: private (prod) or public behind a firewall that denies by default (dev, qa, uat).')
type networkType = {
  @description('true: publicNetworkAccess Disabled and one private endpoint per group ID (prod).')
  private: bool

  @description('Resource ID of snet-pe when private, otherwise empty.')
  peSubnetId: string

  @description('Private DNS zone resource IDs by key (the zoneIds output of private-dns.bicep), {} when not private.')
  dnsZoneIds: object

  @description('ALLOWED_IP_RANGES entries (bare IPv4 address or CIDR), [] in prod. Empty means closed, never open.')
  allowedIpRanges: string[]

  @description('Subnet IDs with service endpoints, for VNet firewall rules. [] in prod.')
  allowedSubnetIds: string[]

  @description('Public IP of the app\'s NAT gateway, for services that have IP rules only. Empty in prod.')
  natIp: string
}

@export()
@description('A role a module grants to a managed identity on the module\'s own resource.')
type grantType = {
  @description('Object ID of a managed identity (principal type ServicePrincipal).')
  principalId: string

  @description('A key of "roles" in modules/roles.json, for example AcrPull.')
  role: string
}

@export()
@description('What already exists in the app resource group. The deploy script probes the group and sets these.')
type existingType = {
  @description('The Logic App workflow exists: never write it again, so a definition designed in the portal survives.')
  logicApp: bool

  @description('nsg-dbw exists: reference it and never rewrite its rules (Databricks manages them).')
  databricksNsg: bool

  @description('nsg-appgw exists: reference it and never rewrite its rules (the owner manages them for the manual Application Gateway).')
  appGwNsg: bool

  @description('Allocated storage of the PostgreSQL server in GiB, which autogrow may have raised; 0 when the server does not exist. Storage cannot shrink, so the template never asks for less. Missing counts as 0.')
  postgresStorageGb: int?
}

@export()
@description('Microsoft Entra administrator of the Azure SQL and PostgreSQL servers (the DB_ADMIN_* tier variables).')
type entraAdminType = {
  @description('Object ID of the Entra group or user.')
  objectId: string

  @description('Display name of the group, or the user principal name of the user; used as the login name.')
  name: string

  @description('Group (the PIM admin group) or User (the owner who ran setup, until PIM groups exist).')
  principalType: ('Group' | 'User')
}

@export()
@description('A PIM group that receives role assignments on the app resource group.')
type groupType = {
  @description('Object ID of the Entra group.')
  id: string

  @description('admin or reader: selects the role set in modules/roles.json "groupKinds".')
  kind: ('admin' | 'reader')
}
