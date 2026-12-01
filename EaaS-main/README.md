# EaaS: Azure environments as a service

EaaS builds a complete Azure environment for an application with one GitHub Actions run. Bicep templates describe the
four tiers, PowerShell scripts deploy them, and the workflows sign in to Azure with OpenID Connect (OIDC).

- **One resource group per app per tier:** `rg-<tier>-<app>`, for example `rg-dev-billing` and `rg-prod-billing`. It
  holds every resource of that tier's column in the matrix below. Another app gets its own resource group.
- **Each tier in its own subscription:** dev, qa, uat and prod each have a subscription and a deploy identity. For a
  test, one sandbox subscription can host several tiers ([sandbox mode](#sandbox-mode)).
- **One Key Vault per resource group** holds every secret of the app.
- **Closed by default:** the data services and VMs use Entra ID sign-in, with keys and local accounts off. prod reaches
  its services through private endpoints. In dev, qa and uat the service firewalls admit only the app's own subnets, its
  NAT IP and the operator ranges in `ALLOWED_IP_RANGES`. The Container Apps environment is internal in every tier.
- **Nothing secret in GitHub:** no client secrets and no GitHub secrets.
- **The platform owner runs it:** teams ask for an environment through another channel; the owner runs the workflow
  with the app name, the owning team and the cost center.

## How it works

| Step | Who and when | What happens |
|---|---|---|
| `setup/Initialize-Tier.ps1` | the owner, once per tier subscription | deploy identity, its roles, Azure Policy, Defender plans, activity-log export, the GitHub environment `<tier>` and its variables |
| `deploy_dev`, `deploy_qa`, `deploy_uat`, `deploy_prod` | the owner, per request | validate the request, run CI on the same commit, compile `environments/<tier>.bicep`, What-If, deploy, remove role assignments the request no longer asks for and the firewall rules of removed `ALLOWED_IP_RANGES` entries, write the job summary |
| `deploy_cleanup_env` | the owner, to remove an app | `plan` lists what would be removed; `destroy` removes the resource group and cleans up what Azure keeps |

Run a deploy with `action` = `what-if` first: it changes no resource and lists the changes in the job summary. It is a
partial preview: What-If cannot analyse a module whose resource names or conditions depend on another module's outputs,
which is true of most modules, and lists those as `not analysed`
([docs/OPERATIONS.md](docs/OPERATIONS.md#reading-a-run)). Then run it again with `deploy`. For a new app the What-If
uses a provisional instance ID: the deploy run draws its own, so the names that end in the 4-hex ID (Key Vault,
storage, databases and others, see [Names](#what-each-tier-deploys)) differ; compare counts and types, and take the
real names from the deploy run's summary. Nothing else pauses a prod deploy except its
typed confirmation (required reviewers need GitHub Enterprise for a private repository). The request record is the run
history, the parameters of the app's subscription deployment `eaas-<tier>-<app>` and the resource group tags.

## What each tier deploys

Each tier file, `environments/<tier>.bicep`, is that tier's column of this matrix with its sizes written out.

| Resource | dev | qa | uat | prod |
|---|---|---|---|---|
| VM - Windows (Windows Server 2025 Azure Edition) | D2s_v5 | D2s_v5 | D2s_v5 | D2s_v5 |
| SQL - VM (SQL Server 2022) | E2s_v5, Developer | E2s_v5, Developer | E2s_v5, Developer | E2s_v5, Standard (pay-as-you-go licence) |
| VM - Linux (Ubuntu 24.04, SSH key only) | D2s_v5 | D2s_v5 | D2s_v5 | D2s_v5 |
| Azure SQL (serverless) | GP_S_Gen5_1 | GP_S_Gen5_1 | GP_S_Gen5_2 | GP_S_Gen5_2, zone-redundant, never pauses |
| PostgreSQL 17 (flexible server) | General Purpose D2ds_v5, no HA | Burstable B1ms | Burstable B2s | D2ds_v5, zone-redundant HA |
| Cosmos DB for NoSQL | serverless | serverless | serverless | serverless, zone-redundant |
| Storage account | Standard_LRS | Standard_LRS | Standard_ZRS | Standard_ZRS |
| Key Vault (RBAC, purge protection) | Standard | Standard | Standard | Standard |
| AKS | Free tier, 1-2 nodes | Free tier, 1-2 nodes | Standard tier, 2-3 nodes | Standard tier, 3-5 nodes, private |
| Azure Container Apps (environment only) | internal | internal | internal | internal, zone-redundant |
| Azure Container Registry | Standard | Standard | Standard | Premium |
| App Service (Linux) | B1 | B1 | P0v3 | P1v3 x2 |
| Function App (Flex Consumption, .NET 10 isolated) | FC1 | FC1 | FC1 | FC1, zone-redundant |
| Logic App | Consumption | Consumption | Consumption | Consumption |
| Redis (Azure Managed Redis) | Balanced_B0 | Balanced_B0 | Balanced_B1 | Balanced_B1, HA |
| Event Grid custom topic | yes | yes | yes | yes |
| Service Bus | Standard | Standard | Standard | Premium, 1 messaging unit |
| Azure OpenAI (gpt-5.4-mini, text-embedding-3-small) | - | - | S0 | S0 |
| Front Door with WAF | - | - | Standard | Premium |
| Azure VPN Gateway (no connection yet) | - | - | VpnGw1AZ | VpnGw1AZ |
| Standard Load Balancer (internal, in front of the VMs) | - | - | yes | yes |
| Azure Bastion | - | - | - | Standard |
| Azure DNS (private zones) | 1 zone (Container Apps domain) | 1 zone | 1 zone | 19 zones |
| Private Link and private endpoints | - | - | - | 19 endpoints |
| Data Lake (ADLS Gen2) | - | - | - | Standard_ZRS |
| Power BI | - | - | - | the organisation's existing Fabric capacity |
| Azure Data Factory | - | - | - | managed virtual network |
| Azure Databricks | - | - | - | Premium, VNet-injected |
| Application Gateway | excluded | excluded | excluded | excluded |

- **Application Gateway** is excluded from the code. The owner builds one by hand where an app needs it; every tier
  reserves an empty subnet for it ([Manual Application Gateway](#manual-application-gateway)).
- **Power BI** uses the organisation's existing Fabric capacity, so prod deploys nothing for that row. Power BI
  workspaces are Fabric objects outside Azure Resource Manager.
- **VMs:** the Windows and Linux VMs use Standard SSD disks in dev and qa; the SQL VM uses Premium SSD in every tier
  (its automated storage configuration requires it), and every uat and prod VM uses Premium SSD. dev, qa and uat VMs
  shut down at 19:00 UTC; prod VMs run continuously and have availability alerts. The deploy starts stopped VMs before
  it updates them.
- **No sample content:** no container app, database schema, queue or VM software. Teams deploy their own.
- **VPN gateway (uat, prod):** every deploy writes the whole gateway, so point-to-site, BGP or active-active settings
  made in the portal are reset by the next deploy. Add them as parameters of `modules/vpn-gateway.bicep` instead.
  Connections (`Microsoft.Network/connections`) are separate resources and are safe to add by hand.

Common to every tier:

| Item | What each app gets |
|---|---|
| Networking | a /20 VNet with 11 subnets (one reserved for an Application Gateway), NSGs, and a NAT gateway with one public IP for all outbound traffic |
| Monitoring and Log Analytics | a workspace (30 days; prod 90), Application Insights, a VM data collection rule, diagnostic settings on every resource, and alerts to `ALERT_EMAIL` when it is set |
| Azure tags | `Application`, `Environment`, `Owner`, `CostCenter` and `ManagedBy=EaaS` on every resource |
| Azure Backup | a Recovery Services vault; the VMs are backed up in uat and prod |
| Entra ID | managed identities for the workloads; Entra sign-in on every data service and on the VMs |
| Azure Policy | assigned to each tier subscription by setup (not in sandbox mode) |
| RBAC with PIM | role assignments on the resource group for the optional PIM groups ([Access](#access)) |

**Names:** resources are named `<abbr>-<app>-<tier>`, for example `vnet-billing-dev`. Names that must be unique in
Azure, or that keep data after deletion, end with the app's random 4-hex instance ID, for example
`kv-billing-dev-3f9a` and `stbillingdev3f9a`. All names come from
[environments/naming.bicep](environments/naming.bicep). Everything EaaS creates for an app is in `rg-<tier>-<app>`, but
Azure itself creates up to four more resource groups for it and does not allow them to be the app's own group:
`rg-<tier>-<app>-aks-nodes` (the AKS node VMs), `rg-<tier>-<app>-cae-infra` (the internal load balancer of the Container
Apps environment), `rg-prod-<app>-dbw-managed` (Databricks) and, in uat and prod, `rg-<tier>-<app>-rp-<n>` for VM
restore points. The AKS and Container Apps groups carry the app's tags, so a filter on `Application = <app>` in the
portal or in Cost Management shows the whole app; the clean-up removes them with the app. `rg-<tier>-eaas-platform`
belongs to the tier, not to an app: setup creates it once for the deploy identity.

## Repository layout

```
environments/dev.bicep, qa.bicep,     one template per tier: the tier's column of the matrix, with literal sizes
  uat.bicep, prod.bicep
environments/naming.bicep             every name and tag
modules/*.bicep                       one module per matrix row or common service; types.bicep holds shared types
modules/roles.json                    the roles EaaS assigns (read by the templates, setup and CI)
scripts/Deploy-App.ps1                deploys one app: checks, What-If, deploy, access and firewall clean-up, summary
scripts/Remove-App.ps1                removes one app: plan or destroy, then clean-up
scripts/EaaS.psm1                     helpers shared by both scripts
scripts/Test-Templates.ps1            CI: lint, build, size, subscription-ID scan, role allow-list
setup/Initialize-Tier.ps1             one-time setup per tier subscription (run by the owner)
setup/tier-baseline.bicep             the deploy identity, its roles, policies, Defender plans, activity-log export
setup/policies.json                   the Azure Policy assignments per tier
tests/<tier>.bicepparam               PSRule inputs with placeholder values (never used to deploy)
tests/Test-Scripts.ps1                offline checks of the scripts
.github/workflows/                    deploy_dev, deploy_qa, deploy_uat, deploy_prod, deploy_cleanup_env,
                                      deploy.yml (shared by the four deploy workflows), ci.yml
.github/actions/setup-bicep/          installs the pinned Bicep CLI
ps-rule.yaml, .ps-rule/               PSRule options and the accepted exceptions
bicepconfig.json                      linter rules; the secret-handling rules are errors
docs/                                 SECURITY.md, OPERATIONS.md, RECOMMENDATIONS.md
```

## One-time setup per tier subscription

The owner runs setup by hand, once per tier subscription, and again whenever `modules/roles.json` or
`setup/policies.json` changes. Setup is safe to rerun and prints every change. The order matters for `roles.json`: when
you add a role, rerun setup before the next deploy; when you drop a group role, move it from `groupKinds` to
`retiredGroupRoles`, rerun setup, deploy every app of the tier (the access clean-up removes its assignments), and only
then delete it from the file. The deploy identity cannot remove an assignment of a role that is in neither list.

**Prerequisites**
- Owner on the subscription, and admin on the GitHub repository.
- PowerShell 7.4 or later, the Azure CLI, the GitHub CLI and the Bicep CLI (setup uses Bicep from `PATH`, otherwise the
  Azure CLI's own copy).
- Signed in with `az login` and `gh auth login`. Setup selects the subscription by ID and stops when its display name
  differs from `-SubscriptionName`; it never relies on the Azure CLI's default subscription.

**Command** for a dedicated tier subscription (qa and uat follow the dev pattern):

```powershell
pwsh setup/Initialize-Tier.ps1 -Tier dev -SubscriptionId <subscription-id> -SubscriptionName '<subscription name>' `
  -Location eastus -GitHubRepository <owner>/<repo> -AllowedIpRanges '<operator ranges>' -AlertEmail <mailbox>

pwsh setup/Initialize-Tier.ps1 -Tier prod -SubscriptionId <subscription-id> -SubscriptionName '<subscription name>' `
  -Location eastus -GitHubRepository <owner>/<repo> -AlertEmail <mailbox>
```

`-AdminGroupId` and `-ReaderGroupId` add the PIM groups ([Access](#access)). `-AllowedIpRanges` takes public IPv4
addresses or /16 to /32 prefixes, comma-separated, at most 20; prod refuses it. `-AlertEmail` is optional.

**What setup does**
1. Checks the subscription, the sign-ins and the optional groups; stops when a repository or organisation variable would
   fill an empty tier variable; warns when another identity trusts the same GitHub subject.
2. Registers the resource providers and the `EncryptionAtHost` feature.
3. Deploys `setup/tier-baseline.bicep`: the resource group `rg-<tier>-eaas-platform` with the deploy identity
   `id-eaas-deploy-<tier>`, whose federated credential trusts only the GitHub environment `<tier>` of this repository;
   its two roles at subscription scope (Contributor, and Role Based Access Control Administrator limited by a
   condition, see [docs/SECURITY.md](docs/SECURITY.md)); the Azure Policy assignments (29 in dev and qa, 30 in uat, 38
   in prod) and Defender plans; the activity-log export to `log-<tier>-eaas-platform`; with `-AlertEmail`, tamper
   alerts.
4. Locks `rg-<tier>-eaas-platform` with the ReadOnly lock `eaas-platform-readonly`, so the pipeline cannot change its
   own identity.
5. Tags the subscription `EaasTier=<tier>`. A deploy refuses a subscription whose tag does not list its tier.
6. Creates the GitHub environment `<tier>`, allows deployments from `main` only where the GitHub plan supports it
   (otherwise it warns; the workflows refuse other branches anyway), and writes the tier variables.
7. Prints the quota usage of the region.

**Tier variables** (GitHub environment variables; there are no GitHub secrets):

| Variable | Required | Value |
|---|---|---|
| `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` | yes | the deploy identity and the subscription |
| `AZURE_LOCATION` | yes | `-Location`, the region of every resource |
| `DB_ADMIN_OBJECT_ID`, `DB_ADMIN_NAME`, `DB_ADMIN_TYPE` | yes | the Entra admin of Azure SQL and PostgreSQL: the admin group (`Group`), or the user who ran setup (`User`) |
| `PIM_ADMIN_GROUP_ID`, `PIM_READER_GROUP_ID` | no | `-AdminGroupId`, `-ReaderGroupId` |
| `ALLOWED_IP_RANGES` | no (dev, qa, uat) | `-AllowedIpRanges`; empty means closed |
| `ALERT_EMAIL` | no | `-AlertEmail`; empty means no alert e-mails |

Rerun setup with the full set of parameters. `-AdminGroupId` and `-ReaderGroupId` left out remove their variables (and
the database admin becomes you). `-AllowedIpRanges` and `-AlertEmail` left out keep the current value; pass `''` to
remove it. GitHub fills a variable that an environment does not have from a repository or organisation variable of the
same name, so setup stops before changing anything when such a variable would fill an empty tier variable (for example
a repository-level `ALLOWED_IP_RANGES` of the old design): delete it with `gh variable delete <name> --repo
<owner>/<repo>` (an organisation variable with `--org <org>` instead), or pass the parameter.

### Sandbox mode

`-Sandbox` lets one test subscription host several tiers:
- it adds the tier to the subscription tag, for example `EaasTier=dev,qa,uat,prod`, instead of replacing it;
- it skips the Azure Policy assignments, because each tier's Deny policies would apply to every tier there;
- it skips the Defender plans, which cost money;
- it stops when the subscription already has EaaS policy assignments from a dedicated setup.

Each tier adds the subscription diagnostic setting `eaas-activity-log-<tier>`, and a subscription allows five. Before you
set up a third or fourth tier, list the settings that exist with
`az monitor diagnostic-settings subscription list --subscription <subscription-id> --query value[].name -o tsv` and free
a slot if needed: organisation policies, Defender or Sentinel often add one.

Without `-Sandbox` the tag must be absent or equal to the tier. In a sandbox, the policy guardrails are not shown,
there is no Defender for Cloud, and the tiers are not isolated: every tier's deploy identity has its roles on the whole
subscription. Use a sandbox for tests only.

## Test in a sandbox

1. **Put the code on `main`.** The workflows run only from `main`.
2. **Sign in, with the subscription named explicitly:**

   ```powershell
   az login --tenant <tenant-id>
   az account set --subscription <subscription-id>
   az account show --query "{name:name, id:id}" -o table
   gh auth login
   ```

3. **Remove the old design's deploy identities before the first setup run.** The four `id-github-eaasdemo-<env>`
   identities trust exactly the GitHub subjects of the new deploy identities, with wider rights, so while they exist a
   job in a GitHub environment could sign in as them; nothing in this design uses them. Delete their role assignments
   first (an identity deleted first leaves orphaned assignments), then their resource groups:

   ```powershell
   $sub = '<subscription-id>'
   foreach ($tier in 'dev', 'qa', 'uat', 'prod') {
     $principal = az identity show -g "rg-$tier-eaasdemo-cicd" -n "id-github-eaasdemo-$tier" --subscription $sub `
       --query principalId -o tsv
     if (-not $principal) { continue }
     $ids = az role assignment list --assignee-object-id $principal --all --subscription $sub --query "[].id" -o tsv
     if ($ids) { az role assignment delete --ids $ids --subscription $sub }
     az group delete -n "rg-$tier-eaasdemo-cicd" --subscription $sub --yes
   }
   ```

   Then delete the custom role `EaaS Resource Lock Operator (<subscription-id>)` if it exists
   ([docs/OPERATIONS.md](docs/OPERATIONS.md#the-old-single-app-design)). Setup warns when another identity still trusts
   the subject.
4. **Run setup for dev in sandbox mode.** The first run also removes the GitHub variables and secrets of the old
   single-app design (`-RemoveLegacySettings`; it prints each one):

   ```powershell
   pwsh setup/Initialize-Tier.ps1 -Tier dev -Sandbox -RemoveLegacySettings -SubscriptionId <subscription-id> `
     -SubscriptionName '<subscription name>' -Location eastus -GitHubRepository <owner>/<repo> `
     -AllowedIpRanges '<your public IPv4>'
   ```

   Without `ALLOWED_IP_RANGES` the app's endpoints admit only its own subnets and NAT IP, so you cannot open them from
   your machine. A corporate proxy can leave through different public addresses for different sites: if the web app
   still answers 403 after a deploy, the table `AppServiceIPSecAuditLogs` in the app's workspace shows the address
   Azure saw (`CIp`); add it to `-AllowedIpRanges` and deploy again. The database admin is you (type `User`) until PIM
   groups exist. For qa, uat or prod, run the same
   command with that `-Tier` and without `-RemoveLegacySettings`; prod takes no `-AllowedIpRanges`. If setup stops
   because a repository variable would fill an empty tier variable, delete it (for example
   `gh variable delete ALLOWED_IP_RANGES --repo <owner>/<repo>`) or pass the parameter, and rerun. To test the tamper
   alerts too, add `-AlertEmail <mailbox>` and run the command a second time: that run lifts the lock and rewrites the
   federated credential and the export, so `alert-dev-eaas-tamper` and `alert-dev-eaas-activity-log` should both
   e-mail the mailbox. If only the tamper alert arrives, the other's resource ID condition does not match the logged
   event. Pick a region where the subscription may create every service: some subscriptions are restricted, for
   example PostgreSQL in East US (`az postgres flexible-server list-skus -l eastus --subscription <subscription-id>`
   then shows `Provisioning is restricted in this region` as the `reason`). The platform resource group stays in the
   region of the first setup run, so choose it before that run.
5. **Remove the old test resource group** `rg-dev-eaasdemo` first if it still exists: it uses quota. See
   [docs/OPERATIONS.md](docs/OPERATIONS.md#the-old-single-app-design).
6. **What-If:** in GitHub, open Actions, `deploy_dev`, Run workflow on `main`, with `action` = `what-if`, an
   `app_name` such as `demo1`, an `owner` such as `team-platform`, a `cost_center` such as `cc-1000`, and the optional
   fields empty. The job summary is titled `deploy_dev: demo1 - WHAT-IF ONLY`. It lists what a deploy would create in
   the modules What-If can analyse: the resource group, the identity, monitoring, the network, backup, access and the
   Logic App. The Key Vault, the data services, AKS, the registry, the Container Apps environment and its private DNS
   zone, the web and function apps, Event Grid, Service Bus and the three VMs count as `not analysed`; the deploy
   creates them too. Its instance ID is provisional (`new, provisional`): the deploy run draws its own, so the names
   that end in the 4-hex ID differ from the ones the What-If lists.
7. **Deploy:** run `deploy_dev` again with the same inputs and `action` = `deploy`. The job polls the deployment every
   minute; the summary shows the duration.
8. **Check the job summary:** the title ends in `DEPLOYED`; `Checks` shows `subscription tag ok`; `Access` shows
   `tier none` and `database admin: <your UPN> (User)`; `Network` shows the app's /20 and NAT IP; the outputs table
   lists the resource group, the Key Vault and the host names; `Outside` lists the resource groups Azure created.
9. **Check the portal:**
   - `rg-dev-demo1` carries the tags `Application`, `Environment`, `Owner`, `CostCenter`, `ManagedBy=EaaS`,
     `EaasInstance`, `EaasAddressPrefix` and `EaasState=Active`.
   - The Key Vault holds `vm-win-admin-password`, `vm-sql-admin-password` and `vm-lnx-ssh-private-key`. Reading them
     needs a Key Vault data role, which only admin groups get; as subscription Owner you can grant yourself Key Vault
     Secrets User on the vault for the test and remove it afterwards.
   - Azure SQL and PostgreSQL show you as Microsoft Entra admin; no SQL login or password exists.
   - The NSGs, the NAT gateway and the empty subnet `snet-appgw` are in `vnet-demo1-dev`.
10. **Run it again:** `deploy_dev` with `deploy` and the same inputs should succeed, with What-If showing mostly
    `NoChange` (some `Modify` entries are known What-If noise: properties that Azure fills in itself) and
    `Credentials` showing that nothing was re-sent. Every What-If also reports the modules it did not analyse
    (`not analysed`, most of them, listed in the summary): expected, see
    [docs/OPERATIONS.md](docs/OPERATIONS.md#reading-a-run).
11. **Clean up:** run `deploy_cleanup_env` with `environment` = `dev`, `app_name` = `demo1` and `mode` = `plan`. The
    summary lists what would be removed and what remains. Then run it with `mode` = `destroy` and `confirm` =
    `destroy-dev-demo1`. A dev app ends `DESTROYED` (dev VMs have no backups). The Key Vault stays soft-deleted for 7
    days and the workspace for 14; a new app gets a new instance ID, so they do not block it.

Test the other tiers one at a time, and remove each app before the next if the quota is small ([Quotas](#quotas)).
Before you test uat, note that its Front Door blocks every client while `ALLOWED_IP_RANGES` is empty. Front Door also
accepts IPv6, but `ALLOWED_IP_RANGES` holds IPv4 only, so a client that connects over IPv6 gets 403 from the WAF even
when its IPv4 address is in the list: test uat over IPv4 (for example `curl -4 https://<frontDoorHostName>/`, or from a
network without IPv6). A first uat or prod deploy takes longer: the VPN gateway alone takes 30 to 45 minutes, and it
starts only after the modules that change the app's subnets (AKS, Container Apps, the web and function apps; in prod also
Bastion, the private DNS zones and Databricks). A uat or prod clean-up runs in two phases because the VMs have
backups ([docs/OPERATIONS.md](docs/OPERATIONS.md#removing-an-app)).

## Request inputs

`deploy_dev`, `deploy_qa`, `deploy_uat` and `deploy_prod`:

| Input | Required | Rule |
|---|---|---|
| `action` | yes | `what-if` (default) or `deploy` |
| `app_name` | yes | 2-10 lower-case letters or digits, starting with a letter; must not contain azure, microsoft, windows, xbox, office or login, and must not be `eaas` (the platform names use it). Resource group `rg-<tier>-<app_name>`. |
| `owner` | yes | the owning team: 3-40 lower-case letters, digits or hyphens; never a person or e-mail. A later run must give the same owner; to hand an app over, edit the `Owner` tag in the portal first. |
| `cost_center` | yes | 1-32 letters, digits, dots, underscores or hyphens |
| `team_admin_group_id` | no, sticky | object ID of the team's own admin group, or `none` |
| `team_reader_group_id` | no, sticky | object ID of the team's own reader group, or `none` |
| `address_prefix` | no | a /20 inside the tier pool for a new app; empty picks a free one. It is recorded at the first deploy and never changes: later runs leave it empty or repeat it; `none` is not accepted |
| `frontdoor_origin_host` | no, sticky (uat, prod) | host name of a manually built Application Gateway, or `none` |
| `confirm` | prod deploy | `deploy-prod-<app_name>` |

**Sticky** inputs (`team_admin_group_id`, `team_reader_group_id`, `frontdoor_origin_host`): empty keeps the recorded
value, `none` clears it and a value sets it. A routine redeploy with empty fields therefore keeps a team's access and the
Front Door origin. The recorded value is the one in the app's last subscription deployment `eaas-<tier>-<app>`; the
resource group tags mirror it. An admin group can edit tags but not that record, so when a tag no longer matches the
record, a run with the field empty stops (`REFUSED: G-5`): set the field explicitly (the intended value, or `none`).

**Address pools:** dev `10.16.0.0/12`, qa `10.32.0.0/12`, uat `10.48.0.0/12`, prod `10.64.0.0/12`, one /20 per app.
They are placeholders until the network team allocates ranges from the organisation's IP plan
([docs/RECOMMENDATIONS.md](docs/RECOMMENDATIONS.md)).

`deploy_cleanup_env`:

| Input | Required | Rule |
|---|---|---|
| `environment` | yes | `dev`, `qa`, `uat` or `prod` |
| `app_name` | yes | as above |
| `mode` | yes | `plan` (default) or `destroy` |
| `confirm` | for `destroy` | `destroy-<environment>-<app_name>` |

**Results** (the job summary title): `deploy_<tier>: <app> - WHAT-IF ONLY`, `DEPLOYED`, `FAILED` or `REFUSED: G-<n>`;
`deploy_cleanup_env: <tier> <app> - PLAN`, `DESTROYED`, `PENDING VAULT DELETION (run deploy_cleanup_env again on or
after <date>)`, `CLEAN-UP FINISHED`, `REFUSED` or `FAILED`. A failed deploy lists the failed operations with a hint;
[docs/OPERATIONS.md](docs/OPERATIONS.md) explains every refusal and hint.

One run per app at a time: a second request for the same app (What-If, deploy or clean-up) waits, and a newer request
replaces one that is still waiting; different apps run in parallel.

## Access

Access is configured later; nothing in the code needs it now.

- **Tier groups:** `PIM_ADMIN_GROUP_ID` and `PIM_READER_GROUP_ID` are optional. When set, every app resource group of
  the tier gets active role assignments for them, and people become eligible members of the groups in PIM for Groups.
- **Team groups:** the `team_admin_group_id` and `team_reader_group_id` inputs add a team's own groups on that app's
  resource group only, in addition to the tier groups.
- **No groups:** no group gets roles; the subscription owner manages access by hand.
- **Database admin:** Azure SQL and PostgreSQL need one Entra admin, given by `DB_ADMIN_*`: the tier admin group once it
  exists, until then the user who ran setup.

| Group kind | Roles on the app's resource group |
|---|---|
| admin | Contributor, Key Vault Secrets Officer, Virtual Machine Administrator Login, Azure Kubernetes Service RBAC Cluster Admin, Storage Blob Data Contributor, Azure Service Bus Data Owner, EventGrid Data Sender, Cognitive Services OpenAI Contributor; Cosmos DB Built-in Data Contributor on the account |
| reader | Reader, Log Analytics Reader, Azure Kubernetes Service RBAC Reader, Azure Kubernetes Service Cluster User Role |

**Adding PIM groups later**
1. Create the groups in Entra ID: security groups with assigned membership, not synced from on-premises (a prod admin
   group should be role-assignable). Enable PIM for Groups and make people eligible members.
2. Rerun the tier's setup command unchanged, adding `-AdminGroupId <object-id>` and `-ReaderGroupId <object-id>`.
3. Run `deploy_<tier>` with `action` = `deploy` for each existing app. That adds the group role assignments and makes
   the admin group the Azure SQL and PostgreSQL admin.
4. PostgreSQL keeps the previous admin (you) until you remove it by hand
   ([docs/OPERATIONS.md](docs/OPERATIONS.md#database-access)).

Removing a group variable (or setting a team input to `none`) removes that group's role assignments at the next deploy
of each app. Giving a team or an app access inside SQL and PostgreSQL is a one-line runbook in
[docs/OPERATIONS.md](docs/OPERATIONS.md#database-access).

## Manual Application Gateway

The code deploys no Application Gateway. Where an app needs one, the owner builds it by hand; the code keeps a place for
it and never undoes it.

1. Use the subnet `snet-appgw` in `vnet-<app>-<tier>` (the fifth /24 of the app's /20, for example `10.16.4.0/24`) for
   a v2 gateway (Standard_v2 or WAF_v2) with a public frontend.
2. It adds one Standard public IP per app. The default regional quota is 10 for most offers, so check the
   [quota table](#quotas) first.
3. Point Front Door at it (uat and prod): rerun `deploy_<tier>` with `frontdoor_origin_host` = `<gateway host name>`.
   The value is sticky; `none` returns to the default origins. Front Door forwards HTTPS only and checks the
   certificate name, so the gateway needs an HTTPS listener with a certificate for that host name, for example a custom
   domain with a certificate in the app's Key Vault (the gateway's identity needs Key Vault Secrets User on that
   secret, granted by the owner). Both routes, `/*` and `/api/*`, then go to the gateway, with that host name as the
   `Host` header and an HTTPS `HEAD /` health probe every 100 seconds. After `none`, the unused origin group
   `og-override` stays in the profile.
4. Add a WAF custom rule on the gateway that blocks requests whose `X-Azure-FDID` header is not the Front Door ID shown
   in the job summary (output `frontDoorId`). From outside the VNet, the subnet's NSG already admits 80 and 443 only
   from `AzureFrontDoor.Backend` in uat and prod, and only from `ALLOWED_IP_RANGES` in dev and qa.
5. Code-owned and owner-owned: the subnet (prefix, NSG association, service endpoints, no delegation, no route table)
   is code-owned, and a redeploy resets portal edits. The NSG `nsg-appgw-<app>-<tier>` is created once and then
   owner-owned: add listener ports there.
6. Before a VPN connection that advertises a default route over BGP is added, put a route table on `snet-appgw` in code
   (`modules/network.bicep`) that disables gateway route propagation or sends 0.0.0.0/0 to the Internet. Forced
   tunnelling is not supported for v2, and Microsoft recommends no user-defined routes otherwise. BGP itself is a
   setting of the VPN gateway, which every deploy rewrites: set it in `modules/vpn-gateway.bicep`, not in the portal.
7. Do not block TCP 65200-65535 from `GatewayManager`, the `AzureLoadBalancer` probes, or the platform health ports
   (TCP 65502 and 54321, UDP 12345). A private (network-isolated) gateway needs a subnet delegation and a feature
   registration: that is a code change in `modules/network.bicep`, not a portal edit.
8. Container apps: the Container Apps environment is internal, so from outside the VNet a container app is reached
   through the gateway. The app needs external ingress, which on an internal environment means the VNet (an app with
   internal ingress answers 404 through the gateway). Use the app's FQDN `<container app>.<containerAppsDefaultDomain>`
   (template output) as the backend, with backend settings HTTPS on port 443 and the well-known CA certificate, and
   take the host name from the backend target; the environment's private DNS zone resolves it inside the VNet.

## Quotas

Request quota per tier subscription and region before onboarding apps; public IPs and vCPUs run out first. Setup prints
the current usage. Defaults vary by offer.

| Limit | Default (most offers) | Per app | Request |
|---|---|---|---|
| Standard public IPv4 addresses per region | 10 | dev and qa 1-2, uat 2-3, prod 3-4 (+1 per manual gateway) | 100 |
| Total regional vCPUs, and the DSv5 and ESv5 families (stopped VMs count) | 20 | dev and qa about 8-10, uat about 10-12, prod about 12-16 plus Databricks clusters | 100 or more (prod 200 or more) |
| AKS clusters per region | 10 | 1 | 100 |
| Role assignments per subscription | 5,000 (fixed) | up to 38 | - |
| Event Grid custom topics per subscription | 100 | 1 | - |
| Front Door WAF policies per subscription | 100 | 1 (uat, prod) | - |
| Private DNS zones per subscription | 1,000 | 1 (dev, qa, uat); 20 (prod: 19 plus the AKS private-cluster zone) | a shared hub ([docs/RECOMMENDATIONS.md](docs/RECOMMENDATIONS.md)) |
| Azure OpenAI accounts per region; tokens per minute | 30; one budget per model | 1 (uat, prod); 2 x 10K | 20K per app |
| Recovery Services vaults | 500 | 1 | - |
| Resource groups per subscription | 980 | 3-5 | - |
| Storage accounts per region | 250 | 2 (prod 3) | - |

Without a shared hub, a tier subscription holds about 100 apps (Event Grid topics) and prod about 50 apps (private DNS
zones), but public IPs and vCPUs run out long before that.

**In a sandbox,** all tiers share one subscription's quota: one app in each of the four tiers needs about 38-48 vCPUs
and 7-11 public IPs, more than the defaults. Deploy one tier at a time unless the quota has been raised.

## Costs

One app costs about **$1,328 a month in uat** ($1,082 if its VMs run only on workdays) and about **$4,019 a month in
prod**, at pay-as-you-go list prices for East US on 2026-11-14, before any usage. Almost all of it is fixed: light usage
adds about $140 in uat and $160 in prod. dev and qa were not priced. [docs/RECOMMENDATIONS.md](docs/RECOMMENDATIONS.md)
has the breakdown, the main cost drivers and the savings of a shared hub after approval.

## More documentation

- [docs/SECURITY.md](docs/SECURITY.md): the controls, the accepted exceptions and the residual risks.
- [docs/OPERATIONS.md](docs/OPERATIONS.md): runbooks for failures, credentials, database access, clean-up and upkeep.
- [docs/RECOMMENDATIONS.md](docs/RECOMMENDATIONS.md): costs and the recommended next steps after the sandbox test.
