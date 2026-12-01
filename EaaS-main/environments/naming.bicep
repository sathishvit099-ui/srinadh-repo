// The only place names and tags are built. Deploys nothing; the tier files import names() and tags().
//
//   Resource group          rg-<env>-<app>                     e.g. rg-prod-billing
//   Resources               <abbr>-<app>-<env>                 e.g. vnet-billing-prod
//   Global or data-keeping  <abbr>-<app>-<env>-<id>            e.g. kv-billing-prod-3f9a
//   Without hyphens         <abbr><app><env><id>               e.g. stbillingprod3f9a
//
// <app> is 2-10 lower-case letters or digits starting with a letter (checked by scripts/EaaS.psm1).
// <id> is the app's 4-hex instance ID, drawn on its first deploy and kept in the resource group tag
// EaasInstance. It goes on names in a global DNS namespace and on names that keep data after deletion,
// so a re-created app never meets (or recovers) a soft-deleted vault or workspace of an earlier one.
// Longest names at app length 10 and env prod: stfunc<app>prod<id> 24 (limit 24), kv-<app>-prod-<id> 23 (24),
// Windows computer names w<app>prod 15 (15).

@export()
@description('The five mandatory tags on the resource group and every taggable resource.')
func tags(app string, env string, owner string, costCenter string) object => {
  Application: app
  Environment: env
  Owner: owner
  CostCenter: costCenter
  ManagedBy: 'EaaS'
}

@export()
@description('Every name of one app in one tier. id is the 4-hex instance ID (resource group tag EaasInstance).')
func names(app string, env string, id string) object => {
  // Resource groups. Azure creates the last four; the names are fixed so the scripts can find them.
  rg: 'rg-${env}-${app}'
  rgAksNodes: 'rg-${env}-${app}-aks-nodes'
  rgCaeInfra: 'rg-${env}-${app}-cae-infra'
  rgDbwManaged: 'rg-${env}-${app}-dbw-managed'
  rpPrefix: 'rg-${env}-${app}-rp-'

  // Networking
  vnet: 'vnet-${app}-${env}'
  nat: 'ng-${app}-${env}'
  pipNat: 'pip-ng-${app}-${env}'
  nsgVm: 'nsg-vm-${app}-${env}'
  nsgDefault: 'nsg-default-${app}-${env}'
  nsgAca: 'nsg-aca-${app}-${env}'
  nsgAppGw: 'nsg-appgw-${app}-${env}'
  nsgBastion: 'nsg-bas-${app}-${env}'
  nsgDbw: 'nsg-dbw-${app}-${env}'

  // Monitoring
  log: 'log-${app}-${env}-${id}'
  appi: 'appi-${app}-${env}'
  dcr: 'dcr-vm-${app}-${env}'
  ag: 'ag-${app}-${env}'
  agShort: take('${app}${env}', 12)
  apr: 'apr-${app}-${env}'
  alertRh: 'alert-rh-${app}-${env}'

  // Identities, vaults
  idWorkload: 'id-${app}-${env}'
  idFunc: 'id-func-${app}-${env}'
  idAks: 'id-aks-${app}-${env}'
  kv: 'kv-${app}-${env}-${id}'
  rsv: 'rsv-${app}-${env}-${id}'

  // Virtual machines
  vmWin: 'vm-win-${app}-${env}'
  vmSql: 'vm-sql-${app}-${env}'
  vmLnx: 'vm-lnx-${app}-${env}'
  hostWin: 'w${app}${env}'
  hostSql: 's${app}${env}'
  hostLnx: 'l${app}${env}'
  sshKey: 'sshkey-${app}-${env}'

  // Data
  sql: 'sql-${app}-${env}-${id}'
  sqlDb: 'sqldb-${app}-${env}'
  psql: 'psql-${app}-${env}-${id}'
  cosmos: 'cosmos-${app}-${env}-${id}'
  redis: 'redis-${app}-${env}-${id}'
  st: 'st${app}${env}${id}'
  stFunc: 'stfunc${app}${env}${id}'
  dls: 'dls${app}${env}${id}'

  // Containers
  aks: 'aks-${app}-${env}'
  cr: 'cr${app}${env}${id}'
  cae: 'cae-${app}-${env}'

  // Apps and integration
  asp: 'asp-${app}-${env}'
  app: 'app-${app}-${env}-${id}'
  aspFunc: 'asp-func-${app}-${env}'
  func: 'func-${app}-${env}-${id}'
  logic: 'logic-${app}-${env}'
  evgt: 'evgt-${app}-${env}-${id}'
  sb: 'sb-${app}-${env}-${id}'
  oai: 'oai-${app}-${env}-${id}'

  // Edge and connectivity (uat, prod)
  afd: 'afd-${app}-${env}'
  afdEndpoint: 'fde-${app}-${env}'
  afdWaf: 'fdfp${app}${env}'
  vgw: 'vgw-${app}-${env}'
  pipVgw: 'pip-vgw-${app}-${env}'
  lb: 'lbi-${app}-${env}'
  bas: 'bas-${app}-${env}'
  pipBas: 'pip-bas-${app}-${env}'

  // Analytics (prod). Power BI uses the organisation's existing Fabric capacity: none is deployed.
  adf: 'adf-${app}-${env}-${id}'
  dbw: 'dbw-${app}-${env}'
}
