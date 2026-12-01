# EaaS security

This page lists the security controls of EaaS, the exceptions it accepts and the risks that remain. The trust
boundary is the GitHub repository: only the platform owner can change the code or run the workflows. The repository is
private and the owner is its only collaborator.

## Controls

### Sign-in to Azure and the deploy identity

- **OIDC only:** each tier subscription has one deploy identity, the user-assigned identity `id-eaas-deploy-<tier>` in
  `rg-<tier>-eaas-platform`. Its federated credential trusts one subject only:
  `repo:<owner>@<ownerId>/<repo>@<repoId>:environment:<tier>` (GitHub's immutable format), so only a job in the GitHub
  environment `<tier>` of this repository can sign in as it. There are no client secrets. Any other identity whose
  federated credential trusts the same subject weakens this: the old design's `id-github-eaasdemo-<env>` identities do,
  with wider rights, so they are removed before the first setup run (README), and setup warns while another identity
  trusts the subject of its tier.
- **Two roles at subscription scope:** Contributor, and Role Based Access Control Administrator limited by the
  condition below. The resource group is created in the same run, so the rights must come from above it.
- **Deliberately absent:** Owner, User Access Administrator, Resource Policy Contributor, any lock role, Microsoft Graph
  permissions and Key Vault data roles. The pipeline cannot assign or exempt policy, create or delete locks or change
  Entra objects. It holds no Key Vault data role, but its subscription-wide Contributor can still reach the break-glass
  secrets indirectly (see [Residual risks](#residual-risks)).
- **ReadOnly lock** `eaas-platform-readonly` on `rg-<tier>-eaas-platform`: without it, the identity's Contributor role
  could add a federated credential to itself that trusts another repository. Contributor cannot delete locks.
- **Owner-run setup:** the identity, its roles, the policies and the Defender plans come from `setup/`, which the owner
  runs by hand with Owner rights. The pipeline never changes them.

### The role-assignment condition

The deploy identity may create and delete only the role assignments EaaS needs: the roles in
[modules/roles.json](../modules/roles.json), to groups (`GROUP_ROLES`, the admin and reader roles) or to service
principals (`SP_ROLES`, the workload roles), and never to itself. For removals, `GROUP_DELETE_ROLES` adds the roles in
`retiredGroupRoles`: they can no longer be assigned, but the access clean-up can still remove their old assignments.
Setup fills in the role IDs and the identity's own object ID (`DEPLOY_PRINCIPAL_ID`) and stores the condition on one
line (version 2.0):

```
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
)
```

No user can be granted a role, and Owner, User Access Administrator and RBAC Administrator are not in either list. CI
checks that every role in the compiled templates is listed in `modules/roles.json` and that every role assignment names
principal type Group or ServicePrincipal. Only the condition, at deploy time, enforces which list a role must come from
for each principal type and that the deploy identity cannot grant roles to itself. Rerun setup after a change to
`modules/roles.json` (the order is in the README, One-time setup).

### Secrets

- **Nothing secret in GitHub:** no repository or environment secrets. The workflows carry only IDs, names and ranges.
- **Break-glass VM credentials** are the only secrets EaaS creates: one 32-character password per Windows VM and SQL
  VM, and one RSA 4096 SSH key for the Linux VM. The deploy script generates each in memory only when its VM is created,
  masks it in the log, passes it to ARM as a secure parameter and writes it once into the app's Key Vault. It is never
  sent again or read back. What-If does not evaluate secure parameters, and the script prints only the change type and
  resource ID of each What-If change.
- **One Key Vault per app:** RBAC authorization, purge protection, soft delete (7 days; prod 90), firewall default
  Deny (prod: no public access, private endpoint), not enabled for template deployment. Admin groups get Key Vault
  Secrets Officer; no workload identity can read the vault, so a compromised app cannot read the break-glass
  credentials. Application secrets that a team adds go into the same vault.
- **No reuse after a clean-up:** a re-created app gets a new random instance ID and therefore a new vault name, so it
  can never recover a previous owner's soft-deleted vault or log workspace.

### Data planes: Entra ID only

| Service | Local or key authentication | How workloads and people sign in |
|---|---|---|
| Storage and Data Lake | shared keys off | Entra roles (Storage Blob Data Contributor; the function host identity owns its storage) |
| Azure SQL | Entra-only authentication | the Entra admin (`DB_ADMIN_*`); an admin creates users for the app identity and teams |
| PostgreSQL | password authentication off | the Entra admin; an admin creates Entra principals |
| Cosmos DB | local auth and key-based metadata writes off | Cosmos DB Built-in Data Contributor (data-plane role) |
| Azure Managed Redis | access keys off | an access policy assignment for the workload identity |
| Service Bus, Event Grid, Azure OpenAI | local auth off | Data Sender and Receiver, EventGrid Data Sender, Cognitive Services OpenAI User |
| Container Registry | admin user and anonymous pull off | AcrPull for the workload and AKS identities |
| Log Analytics, Application Insights | local auth off | Monitoring Metrics Publisher; VM agents use the VMs' identities |
| AKS | local accounts off | Entra ID with Azure RBAC; pods use workload identity |
| Web and function apps | FTP and SCM basic authentication off | Entra-authenticated deployment |
| VMs | the local admin is break-glass only | Entra sign-in (Virtual Machine Administrator Login) |

TLS 1.2 is the minimum wherever a service lets it be set, and the apps accept HTTPS only. VMs use Trusted Launch,
encryption at host, automatic patching and no public IPs; storage accounts use infrastructure encryption.

### Network: closed by default

| | dev, qa | uat | prod |
|---|---|---|---|
| PaaS data services | public endpoint, firewall default Deny: the app's subnets, its NAT IP where a service has only IP rules, and `ALLOWED_IP_RANGES` | same | public access off, 19 private endpoints and the app's own privatelink DNS zones |
| Web and function apps | default Deny: `ALLOWED_IP_RANGES` and the reserved `snet-appgw` | same, plus Front Door (service tag and the `X-Azure-FDID` header check) | public access off; Front Door Premium over Private Link |
| Front Door WAF | - | Standard: rate limit and an allow-list that blocks every client while `ALLOWED_IP_RANGES` is empty | Premium: Default Rule Set 2.2, Bot Manager 1.1 and rate limit, Prevention mode |
| AKS API server | public, authorized ranges: the NAT IP and `ALLOWED_IP_RANGES`, never open | same | private cluster |
| Container Apps environment | internal: reached from the VNet only, for example through the manual Application Gateway | same | same, zone-redundant |
| VM access | Run Command; no public IPs | same | Bastion Standard with Entra sign-in; no public IPs |
| Outbound traffic | one NAT gateway per app; NSGs deny outbound SSH, RDP and WinRM | same | same |

When `ALLOWED_IP_RANGES` is empty, the dev, qa and uat services admit only the app's own subnets and NAT IP; closed
endpoints never break a deployment, because ARM uses the control plane. Nothing connects to or changes an existing
network: each app VNet stands alone. Trusted Azure services (for example Event Grid or Azure Monitor delivering with a
managed identity) pass the Service Bus firewall only on Premium (prod); on Standard (dev, qa, uat) the IP firewall
blocks such deliveries.

### Policy, Defender and audit (dedicated tier subscriptions)

- **Azure Policy** from `setup/policies.json`: 29 assignments in dev and qa, 30 in uat and 38 in prod. Deny where every
  EaaS template complies (allowed locations, Key Vault soft delete, purge protection and RBAC, storage shared-key
  access, Entra-only SQL, local authentication off on Cosmos DB, Service Bus, Event Grid and Azure AI, HTTPS-only apps,
  no public IPs on NICs, and in prod no public network access on the data services); Audit elsewhere. The owner
  assigns them; the pipeline cannot assign, change or exempt them.
- **Defender for Cloud:** Defender for SQL (servers and SQL VMs) in every tier; in uat and prod also the plans for
  servers, storage, Key Vault, containers, App Service, open-source databases, Cosmos DB and Resource Manager.
- **Audit trail:** the subscription activity log goes to `log-<tier>-eaas-platform` (90 days; prod 365). With
  `ALERT_EMAIL`, setup adds tamper alerts for deleted diagnostic settings, policy assignments and locks; for written
  policy exemptions, Defender plans and federated credentials (on any managed identity); and for any change to the
  activity-log export `eaas-activity-log-<tier>` itself. They catch mistakes rather than a deliberate attacker: a
  Contributor can first mute their e-mails with an alert processing rule of type Suppression, which raises no alert of
  its own; the export still records it.
- **Sandbox mode** assigns no policies and enables no Defender plans; see the residual risks.

### Workflows and CI gates

- Every workflow starts with `permissions: {}`. Only the deploy job and the clean-up job get `id-token: write`; the
  request checks before them run without it, so they cannot sign in to Azure.
- Request inputs reach the scripts only through environment variables, never as expressions inside a script, and are
  checked against strict rules twice: before CI and again in the deploy job.
- Actions are pinned to full commit SHAs, and Bicep is pinned by version and SHA-256. Checkouts keep no credentials.
- Deployments run from `main` only. A prod deploy needs the typed `deploy-prod-<app>`, and a clean-up runs as `plan`
  unless `mode` is `destroy`, which needs the typed `destroy-<tier>-<app>`.
- **Request record:** the sticky values (team groups, Front Door origin host) come from the parameters of the app's
  last subscription deployment `eaas-<tier>-<app>`, which groups with rights only on the resource group cannot write.
  Admin groups (Contributor) can edit the resource group tags that mirror them, so a run stops (`G-5`) when a tag no
  longer matches the record instead of granting roles to a group planted in a tag.
- **Repository variables:** GitHub fills a variable that an environment does not have from a repository or
  organisation variable of the same name, so setup stops when such a variable would fill an empty tier variable (for
  example `ALLOWED_IP_RANGES` or `PIM_ADMIN_GROUP_ID`).
- Every deploy runs CI on the same commit first:

| Gate | What it enforces |
|---|---|
| Bicep lint and build (`scripts/Test-Templates.ps1`) | the secret-handling and portability linter rules are errors; every tier, the baseline and the fixtures compile; templates stay under 3.5 MB; no hard-coded subscription IDs; every role assignment uses a role from `modules/roles.json` and principal type Group or ServicePrincipal |
| `tests/Test-Scripts.ps1` | offline checks of the input rules, the address picker, sticky values and the request record, the access reconcile, the firewall-rule and resource-group clean-up selection, `modules/roles.json` and the password rules; no script prints a password, key or token |
| PSRule for Azure (baseline `Azure.GA_2025_12`) | about 2,500 rule checks on the resources each tier deploys, with 0 failures; accepted exceptions are suppressions that expire |
| TruffleHog | no verified or unknown secret in new commits, or in the whole history for manual and deploy runs |
| actionlint and zizmor | workflow correctness and GitHub Actions security, such as template injection, permissions and pinning |
| Dependabot | weekly SHA updates of the pinned actions, after a 7-day cooldown |

## Accepted exceptions

| Exception | Where | Compensating control |
|---|---|---|
| PaaS endpoints are public behind their firewalls | dev, qa, uat | default Deny, the app's subnets and NAT IP plus `ALLOWED_IP_RANGES` only, Entra-only sign-in; prod is private |
| Redis and Container Registry Standard have no IP firewall | dev, qa, uat | Entra-only sign-in; prod uses private endpoints |
| Log Analytics and Application Insights accept public ingestion and queries | all | local authentication off (Entra only); an Azure Monitor Private Link Scope is a later step |
| Logic App Consumption has no private networking, and its trigger keeps a SAS | all | set at creation: triggers admit only other Logic Apps, and run-history contents are hidden, unless `ALLOWED_IP_RANGES` was set |
| Databricks workspace UI and API are public | prod | Entra sign-in; clusters are VNet-injected without public IPs |
| uat Front Door WAF has custom rules only (Standard tier) | uat | IP allow-list and rate limit; prod uses Premium with managed rules |
| Recovery Services vault is not immutable | all | soft delete keeps deleted backups 14 days; the clean-up must be able to delete backups |
| SQL vulnerability assessment comes from Defender for SQL | all | on in dedicated tier subscriptions; off in a sandbox |
| Break-glass secrets have no expiry | all | an expired secret would lock admins out; rotation is a runbook ([OPERATIONS.md](OPERATIONS.md#vm-credentials)) |

**PSRule suppressions.** Each accepted PSRule failure is a suppression group in
[.ps-rule/Suppression.Rule.yaml](../.ps-rule/Suppression.Rule.yaml). A group matches one resource type, the name
prefix, the `Environment` tag where it is tier-specific, and the control it relies on, so it stops applying when that
control is removed. Every group expires on 2027-06-30; an expired group fails CI until it is reviewed. The AKS platform
log categories are configured in [ps-rule.yaml](../ps-rule.yaml), not suppressed.

| Group | Rules | Tiers | Reason |
|---|---|---|---|
| NonProdCosmosDb | Cosmos.PublicAccess, Cosmos.AvailabilityZone | dev, qa, uat | public behind its firewall, no Azure-services bypass, keys off; one zone for cost |
| NonProdEventGridPublicEndpoint | EventGrid.TopicPublicAccess | dev, qa, uat | IP rules admit only the allowed ranges and the NAT IP; keys off |
| UatOpenAiPublicEndpoint | AI.PrivateEndpoints | uat | default-deny firewall, keys off |
| NonProdContainerAppsEnvironment | ContainerApp.AvailabilityZone | dev, qa, uat | one zone (cost); internal like prod |
| DatabricksWorkspaceUi | Databricks.PublicAccess | prod | UI public with Entra sign-in; clusters without public IPs |
| PlatformManagedNsgOutbound | NSG.LateralTraversal | all | `nsg-bas`, `nsg-appgw` and `nsg-dbw` cannot deny outbound RDP and SSH (Bastion, Application Gateway v2 and Databricks requirements) |
| StandaloneAppNetwork | VNET.FirewallSubnet | all | no hub firewall in this delivery; egress through the app's NAT gateway |
| EventGridNoIdentity | EventGrid.ManagedIdentity | all | the topic delivers nothing with an identity |
| FrontDoorNoIdentity | FrontDoor.ManagedIdentity | uat, prod | no custom-domain certificate to read from Key Vault yet |
| SingleRegionLogAnalytics | Log.Replication | all | one region per app |
| SingleRegionRegistry | ACR.GeoReplica | all | one region per app |
| VmAutomaticPatching | VM.MaintenanceConfig | all | automatic patching with periodic assessment |
| SqlDefaultMaintenanceWindow | SQL.MaintenanceWindow | all | default window until an app agrees a schedule |
| SqlVulnerabilityAssessmentViaDefender | SQL.VAScan | all | through Defender for SQL (not in a sandbox); Entra-only sign-in, auditing to Log Analytics |
| VpnGatewayWithoutConnections | VNG.VPNActiveActive, VNG.MaintenanceConfig | uat, prod | no connection yet |
| WebAppHealthCheckByTeam | AppService.WebProbe, AppService.WebProbePath | all | the app is empty; the team sets its health path |
| LoadBalancerTcpProbe | LB.Probe | uat, prod | the VMs start without an application |
| RecoveryVaultTeardown | RSV.Immutable, RSV.ReplicationAlert | all | mutable so the clean-up can delete backups; no Site Recovery |
| AksCiliumNoContainerInsights | AKS.NetworkPolicy, AKS.ContainerInsights | all | Cilium enforces network policy (rule false positive); Container Insights off for cost |
| FlexConsumptionPlan | AppService.PlanInstanceCount, AppService.AvailabilityZone | all | the rule does not know Flex Consumption |
| SqlVmDiskCaching | VM.DiskCaching | all | SQL Server on Azure VM disk guidance |
| UatStandardFrontDoorWaf | FrontDoorWAF.RuleGroups | uat | Standard cannot run managed rule sets |
| NonProdAksPool | AKS.AvailabilityZone, AKS.MinNodeCount | dev, qa, uat | small single-zone pool (cost, quota) |
| DevQaAksFreeTier | AKS.UptimeSLA, AKS.DefenderProfile | dev, qa | Free tier without the Defender sensor (cost) |
| NonProdWebPlan | AppService.PlanInstanceCount, AppService.AvailabilityZone | dev, qa, uat | one instance in one zone (cost) |
| DevQaBasicWebPlan | AppService.MinPlan | dev, qa | Basic B1 (cost) |
| NonProdPostgreSql | PostgreSQL.ZoneRedundantHA, PostgreSQL.GeoRedundantBackup | dev, qa, uat | no HA (cost): qa and uat are Burstable, which cannot run HA; dev is the smallest General Purpose size |
| UatLoadBalancerFrontend | LB.AvailabilityZone | uat | regional frontend like the uat VMs |
| NonProdStandardRegistry | ACR.ExportPolicy | dev, qa, uat | export cannot be turned off on Standard (cost) |
| DevQaLocalStorage | Storage.UseReplication | dev, qa | locally redundant storage (cost) |
| DevQaSingleVms | VM.Standalone | dev, qa | single VMs; the Windows and Linux VMs on Standard SSD (cost) |

## Residual risks

- **The condition cannot limit scope.** The deploy identity can grant the allowed roles at any scope in its
  subscription and to any group. As Contributor it can also create a managed identity outside the locked platform group,
  give it a federated credential that trusts another issuer, and grant it a workload role, for example Storage Blob Data
  Owner at subscription scope. The condition trusts the principal type stated in the request, so such an identity
  declared as `Group` might also receive a group role such as Key Vault Secrets Officer (not verified; worth one negative
  test in the sandbox). Mitigations: the owner-only repository, the activity-log export, the tamper alert on written
  federated credentials (with `ALERT_EMAIL`; an alert processing rule can mute it, see Audit trail above), and a monthly
  review of subscription-scope role assignments (`az role assignment list --scope /subscriptions/<subscription-id>`),
  of federated credentials on managed identities, and of alert processing rules (`az monitor alert-processing-rule
  list --subscription <subscription-id>`, extension `alertsmanagement`; the apps' own rules only add action groups).
- **Contributor reaches beyond Azure RBAC.** The deploy identity (in its whole subscription) and each admin group (on
  its app's resource group) can change the SQL and PostgreSQL Entra admins, add Cosmos DB and Redis data grants, run
  commands on VMs and re-enable local authentication. They can also reach the Key Vault secrets: enable template
  deployment on an app vault and reference a secret in a deployment (Contributor includes
  `Microsoft.KeyVault/vaults/deploy/action`, and ARM passes the vault firewall as a trusted service), or reset a VM's
  local password. Every EaaS deploy sets `enabledForTemplateDeployment` back to false. The controls are the owner-only
  repository, PIM for the admin groups, the activity-log export and, in dedicated tiers, the Deny policies for the most
  important settings.
- **Resource group tags are editable by admin groups.** The scripts read the request record from the subscription
  deployment and compare the tags with it; `EaasInstance` and `EaasAddressPrefix` are only checked for a valid format, so
  a changed one makes the next deploy fail or create resources under new names, never grant access.
- **Anyone with write access to the repository can deploy.** Required reviewers need GitHub Enterprise for a private
  repository, and some plans do not enforce the `main`-only branch policy (the scripts refuse other branches, which
  stops mistakes, not a malicious writer). Keep the owner as the only collaborator.
- **Sandbox mode is not isolated.** Every tier's deploy identity has its roles on the whole sandbox subscription, and
  there are no Deny policies and no Defender plans. Use a sandbox for tests only.
- **Leftover allowed ranges.** When `ALLOWED_IP_RANGES` shrinks, a deploy removes the Azure SQL and PostgreSQL firewall
  rules of the removed entries (a rule it cannot remove is a warning), but the Logic App access control and
  `nsg-appgw` keep the ranges they were created with until the owner changes them; the deploy warns
  ([OPERATIONS.md](OPERATIONS.md#allowed_ip_ranges-changes)).
- **Previous PostgreSQL admin.** When `DB_ADMIN_OBJECT_ID` changes, Azure SQL gets the new admin, but PostgreSQL keeps
  the previous one until it is removed by hand ([OPERATIONS.md](OPERATIONS.md#database-access)).
- **Break-glass credentials** can be read by every member of an active admin group (Key Vault Secrets Officer), and they
  do not rotate on their own.
- **After a clean-up,** a soft-deleted Key Vault (7 days; prod 90) and Cosmos DB continuous backups can be recovered by
  people with rights at resource group or subscription scope; the pipeline never recovers them.
- **Principal type is not verified.** Whether ARM rejects a role assignment whose principal type does not match the real
  principal (a user ID typed as a team group) is undocumented. The job summary echoes every group ID for the owner to
  check.
- **Supply chain:** the PSRule modules are installed from the PowerShell Gallery by version without a hash check, and
  the TruffleHog action is pinned by commit but runs an image chosen by version tag, not by digest.
