# EaaS operations

Runbooks for the platform owner. Before running the `az` commands below, select the tier's subscription with
`az account set --subscription <subscription-id>` (or add `--subscription` to each command): never rely on the Azure
CLI's default subscription. `<tier>` is dev, qa, uat or prod; `<app>` is the app name; `<id>` is the app's instance ID
(resource group tag `EaasInstance`).

## Reading a run

Each run writes a job summary titled `deploy_<tier>: <app> - <STATUS>` or `deploy_cleanup_env: <tier> <app> - <STATUS>`.
Its lines show the request, the access (groups and database admin), the network, the instance ID, the checks, the What-If
counts, the deployment, the Private Link approvals (prod) and the resource groups Azure created. The What-If list
starts with what needs attention (Delete, Unsupported, Create, Modify); some Modify entries are What-If noise
(properties that Azure fills in itself). What-If skips a module whose resource names or conditions depend on another
module's outputs (for example the VMs, which get the Key Vault name). That is true of most modules: the Key Vault, the
data services, AKS, the registry, the Container Apps environment and its private DNS zone, the web and function apps,
Event Grid, Service Bus and the three VMs; in uat and prod also Azure OpenAI and the Front Door endpoint and routes; in
prod also the private DNS zones, the Data Lake and Data Factory. The preview is therefore partial, and a deploy creates
more than it lists. The What-If line then adds `not analysed: <n> diagnostic(s)`, and the summary lists them
(`NestedDeploymentShortCircuited`, expected on every run); only an Error-level diagnostic raises a warning. A deploy
adds a table of the template outputs; a failure adds `Error` and `Hints`. Problems that do not stop a deploy, such as a
role assignment or firewall rule it could not remove, appear under `Warnings` with the command to run by hand. GitHub
keeps run logs for 90 days; the subscription activity log is kept in `log-<tier>-eaas-platform`.

The checks show `old deployment record ... deleted` when a new app's run (What-If too) deletes the unused record
`eaas-<tier>-<app>` that an earlier app of the same name left in another region: Azure refuses to reuse a deployment
name in another region.

Template outputs (no secrets): `resourceGroupName`, `keyVaultName`, `natPublicIp`, `webAppHostName`,
`functionAppHostName`, `containerRegistryLoginServer`, `aksName`, `containerAppsDefaultDomain`, `sqlServerFqdn`,
`postgresFqdn`, `cosmosEndpoint`, `redisHostName`, `serviceBusEndpoint`, `eventGridEndpoint`, `groupAssignmentNames` and
`nsgNames`; uat and prod add `openAiEndpoint`, `frontDoorHostName` and `frontDoorId`; prod adds
`frontDoorPrivateLinkTargetIds`, `dataLakeId`, `dataFactoryName`, `databricksUrl` and
`dataFactoryManagedPrivateEndpointNames`.

## Refusals

A refusal stops the run before it changes anything that the guard protects.

| Refusal | Meaning | What to do |
|---|---|---|
| `G-1` | an input or tier variable breaks its rule (the message names it), a prod deploy lacks `confirm`, or `frontdoor_origin_host` is set in dev or qa | correct the input; for a tier variable, rerun setup |
| `G-2` | the run is not from `main` | run the workflow from `main` |
| `G-3` | the subscription's `EaasTier` tag does not list the tier (the tag is lower case, comma-separated, without spaces, for example `dev,uat`) | check `AZURE_SUBSCRIPTION_ID` of the GitHub environment, or run setup (with `-Sandbox` for a shared test subscription) |
| `G-5` | the resource group exists but was not created by EaaS for this app and tier, another owner holds the app name, or a request-record tag (`EaasTeamAdminGroup`, `EaasTeamReaderGroup`, `EaasOriginHost`) no longer matches the app's last subscription deployment `eaas-<tier>-<app>` | choose another app name; for a deliberate hand-over, edit the `Owner` tag in the portal and rerun; for a changed tag, find out who changed it (activity log), then rerun with that input set explicitly (the intended value, or `none`) |
| `G-6` | the app is being removed (`EaasState` `Deleting` or `PendingVaultDeletion`), or a request-record tag is damaged | finish with `deploy_cleanup_env`; restore a damaged `EaasInstance` or `EaasAddressPrefix` tag from an earlier run's summary |
| `G-7` | a deployment of this app is still running in Azure | wait until it finishes, then rerun |
| `G-8` | the address prefix is outside the tier pool, overlaps another VNet, differs from the recorded one, or the pool is full | leave `address_prefix` empty, or choose another free /20; a recorded prefix cannot change |
| `G-9` | the Linux VM exists but its public key resource `sshkey-<app>-<tier>` is missing or ambiguous | restore the public key resource with the VM's key, or delete the VM so the next deploy re-creates it with a new key |
| `G-10` | after the deploy: the template's NSG names or role-assignment count differ from what the script expects | a template or script change is inconsistent: fix the code; the access clean-up was skipped |
| `Locks` | a lock on the resource group, its resources, its Azure-created groups or the subscription stops a clean-up | the owner removes the lock, if the removal is intended |
| `Backup` | the vault holds backup items that are not Azure VMs | stop their protection by hand, then rerun |

## Failed deploys

The summary lists each failed operation and adds a hint when the error code is known:

| Error | Hint |
|---|---|
| `PrincipalNotFound` | a new identity has not replicated yet: rerun |
| `AuthorizationFailed` on `roleAssignments/write` | a role or principal type is not allowed by the deploy identity's condition: check `modules/roles.json`, then rerun setup |
| `AuthorizationFailed` on `roleAssignments/delete` (a warning; the deploy goes on) | the condition does not let the deploy identity remove an assignment of that role: delete it by hand; to drop a role, move it to `retiredGroupRoles` and rerun setup before the next deploy ([Access changes](#access-changes)) |
| `RoleAssignmentExists` | an assignment with another name exists for the same principal, role and scope (made by hand): delete it, rerun |
| `QuotaExceeded`, `SkuNotAvailable`, `OperationNotAllowed` (quota) | request quota ([README](../README.md#quotas)) or choose another size or region |
| `NameNotAvailable`, `StorageAccountAlreadyTaken`, `VaultAlreadyExists` | a global name is taken: delete the failed first-run resource group and rerun (a new instance ID is drawn) |
| `ReservedResourceName` | the app name contains a reserved word: choose another |
| `PropertyChangeNotAllowed` | a create-time setting changed (AKS node group, retention, hierarchical namespace, zones): revert it, or remove the app and deploy it again |
| `OperationNotAllowed` (VM not running) | a VM was stopped during the run (19:00 UTC shutdown): rerun |
| `InvalidDeploymentLocation` | `AZURE_LOCATION` changed after the app was created: keep the original region |
| `RequestDisallowedByPolicy` | a Deny policy refused a resource: fix the template, or set that entry to Audit in `setup/policies.json` and rerun setup |
| `InUseSubnetCannotBeDeleted` | a subnet in use is missing from `modules/network.bicep` (for example `snet-appgw`): restore it |
| `ScopeLocked` | a lock blocks the change: the owner removes it |

Other cases:
- **`AnotherOperationInProgress` or `ReferencedResourceNotProvisioned` on the VNet** during a first uat or prod deploy:
  the VPN gateway takes 30 to 45 minutes, so the tier files start it after the modules that change the app's subnets. If
  it still happens (for example after a module was added), rerun when the gateway is ready.
- **`RoleAssignmentUpdateNotPermitted`:** an identity was deleted and re-created by hand (for example
  `id-func-<app>-<tier>`), so an assignment with the same name now points at a new principal. Delete the old assignment
  (`az role assignment delete --ids <assignment id>`; the failed operation names the scope), then rerun.
- **"Still running in Azure after 225 minutes":** the deployment goes on in Azure. Rerun after it finishes; a rerun is
  safe.
- **A half-done first deploy:** rerun with the same inputs; it completes the deployment. A role assignment that fails
  because a new identity is not yet visible heals on the rerun.

## VM credentials

Each VM has a local administrator `azureadmin` for break-glass use only; people sign in with Entra ID. The credentials
are in the app's Key Vault `kv-<app>-<tier>-<id>`: `vm-win-admin-password`, `vm-sql-admin-password` and
`vm-lnx-ssh-private-key`. The Linux public key is the resource `sshkey-<app>-<tier>`.

- **Reading a secret** needs Key Vault Secrets Officer (admin groups, after PIM activation) and network access to the
  vault: an address in `ALLOWED_IP_RANGES` in dev, qa and uat; from the VNet in prod (Bastion to a VM).
- **Signing in:** prod has Bastion with Entra sign-in. dev, qa and uat VMs have no public IP and no Bastion; use Run
  Command (`az vm run-command invoke`) or add a path later (a point-to-site VPN on the uat gateway). Point-to-site, BGP
  and active-active are properties of the gateway, which every deploy writes again: add them as parameters of
  `modules/vpn-gateway.bicep`, never in the portal, or the next deploy resets them. Connections
  (`Microsoft.Network/connections`) are separate resources and safe to add by hand.
- **A VM deleted by hand** is re-created by the next deploy with a new credential (a new secret version).
- **A secret deleted or lost while its VM exists:** the deploy warns. Reset the password on the VM (portal: the VM,
  Reset password; or `az vm user update -g rg-<tier>-<app> -n vm-win-<app>-<tier> -u azureadmin -p <new password>`), then
  store it as a new version of the same secret (portal, or `az keyvault secret set --vault-name kv-<app>-<tier>-<id>
  --name vm-win-admin-password --file <file>` from a file you delete afterwards). The pipeline never re-sends a
  password to an existing VM, so the reset sticks.
- **Rotating the Linux key** (not yet tested): generate a new key pair, add it with `az vm user update
  -g rg-<tier>-<app> -n vm-lnx-<app>-<tier> -u azureadmin --ssh-key-value <public key file>` (this appends the key),
  remove the old key from `/home/azureadmin/.ssh/authorized_keys` with Run Command, and store the new private key as a
  new version of `vm-lnx-ssh-private-key`. Leave `sshkey-<app>-<tier>` unchanged: the template keeps sending the
  original public key, which only matters when the VM is created. If in doubt, delete the VM instead; the next deploy
  re-creates it with a new key.

## Database access

Azure SQL and PostgreSQL accept Entra sign-in only. Their admin is `DB_ADMIN_NAME` (a group, or the user who ran setup).
If the admin is a PIM group, activate your membership first. Connect from an address in `ALLOWED_IP_RANGES` (dev, qa,
uat) or from the VNet (prod).

**Give the app's workload identity access** (the web app, function app and containers use `id-<app>-<tier>`):

```sql
-- Azure SQL, in the database sqldb-<app>-<tier>
CREATE USER [id-<app>-<tier>] FROM EXTERNAL PROVIDER;
ALTER ROLE db_datareader ADD MEMBER [id-<app>-<tier>];
ALTER ROLE db_datawriter ADD MEMBER [id-<app>-<tier>];
```

```sql
-- PostgreSQL, in the postgres database, as the Entra admin
SELECT * FROM pgaadauth_create_principal('id-<app>-<tier>', false, false);
-- then GRANT the privileges the app needs on its database and schema
```

For PostgreSQL, sign in with the admin's name as user and an Entra token as password:
`az account get-access-token --resource-type oss-rdbms --query accessToken -o tsv`.

**Give a team access:** the same statements with the team group's display name, for example
`CREATE USER [<team group name>] FROM EXTERNAL PROVIDER;`. Team groups are never the server admin: Azure SQL allows one
Entra admin, and it belongs to the tier.

**Changing the database admin** (for example when PIM groups are added): rerun setup, which sets the new `DB_ADMIN_*`
and warns, then deploy each app.
- Azure SQL: the deploy replaces the admin.
- PostgreSQL: the deploy adds the new admin, but the previous one stays on every existing server. Remove it in the
  portal: the server, Authentication, the delete icon next to the old admin, Save.
- `DB_ADMIN_TYPE` is exactly `Group` or `User`, and `DB_ADMIN_NAME` cannot contain `#`, so a guest account cannot be the
  admin: use a member account or a group.

## Access changes

- **Tier groups:** rerun setup with `-AdminGroupId` and `-ReaderGroupId` (or without them to remove them), then deploy
  each app of the tier. A What-If run first shows `a deploy would remove: <n>`.
- **Team groups:** set the input to an object ID to add a group, or to `none` to remove it. An empty input keeps the
  recorded group.
- **What the clean-up removes:** after every successful deploy, the script deletes role assignments on the app's
  resource group that EaaS made (description `eaas-managed`, principal type Group) and that the request no longer asks
  for. A group that stops being an admin group also loses its Cosmos DB data-plane grant. Assignments made by hand,
  assignments at other scopes and the workload identities' assignments are never touched.
- **Hand-over to another team:** edit the `Owner` tag of `rg-<tier>-<app>` in the portal, then run the deploy with the
  new `owner`.
- **Tags added by hand** to the resource group do not survive a deploy: the template writes the tags. The sticky
  values come from the app's last subscription deployment, not from the tags; a request-record tag that someone changed
  stops the next run with an empty field (`G-5`).
- **Changing `modules/roles.json`:** to add a role, rerun setup for each tier first, then deploy. To drop a group role,
  move it from `groupKinds` to `retiredGroupRoles` (keep its ID in `roles`), rerun setup, deploy every app of the tier so
  the clean-up removes its assignments, then delete it from the file. The deploy identity cannot remove an assignment
  of a role that is in neither list; the deploy then warns and names the assignment to delete by hand.

## ALLOWED_IP_RANGES changes

Set the ranges with setup (`-AllowedIpRanges`; `''` removes them), then deploy each app of the tier. Most rules are
properties that every deploy rewrites: storage, Cosmos DB, Key Vault, Azure OpenAI, Event Grid, Service Bus, the web and
function apps, the AKS authorized ranges and the uat Front Door WAF. Three are not:
- **Azure SQL and PostgreSQL** firewall rules are child resources named `allowed-ip-range-<n>`, which an incremental
  deployment never deletes. After a successful deploy (dev, qa, uat), the script deletes the ones whose entry the list no
  longer has; a What-If run lists them. A rule it cannot delete is a warning; delete it by hand:
  `az sql server firewall-rule list -g rg-<tier>-<app> -s sql-<app>-<tier>-<id> -o table`, then
  `az sql server firewall-rule delete -g rg-<tier>-<app> -s sql-<app>-<tier>-<id> -n <rule>`;
  `az postgres flexible-server firewall-rule list -g rg-<tier>-<app> -s psql-<app>-<tier>-<id> -o table`, then
  `az postgres flexible-server firewall-rule delete -g rg-<tier>-<app> -s psql-<app>-<tier>-<id> -n <rule> --yes`.
  Rules with other names (`nat-gateway-egress`, rules added by hand) are never touched.
- **The Logic App** access control is set when the workflow is created and never rewritten: change it in the portal.
- **`nsg-appgw-<app>-<tier>`** is created once and then owner-owned: change its web rule by hand.

The first deploy after a change warns when the Logic App or `nsg-appgw` exists and keeps the ranges it was created with.

## Removing an app

`deploy_cleanup_env` with `mode` = `plan` reads everything and reports what would be stopped, deleted, purged and kept.
With `mode` = `destroy` and `confirm` = `destroy-<tier>-<app>` it:
1. checks the request, the subscription tag, the ownership tags and the locks;
2. marks the resource group `EaasState=Deleting`;
3. stops the VM backups and deletes their data (the items stay soft-deleted for 14 days);
4. deletes the resource group (VMs force-deleted) and waits for it, for up to 165 minutes;
5. deletes the Container Apps infrastructure group and restore-point groups that outlived their parents, purges the
   soft-deleted Azure OpenAI account (otherwise its name stays blocked for 48 hours) and reports the soft-deleted Key
   Vault.

**Two phases in uat and prod.** A vault that holds soft-deleted backup items may survive the group deletion. Then the
resource group keeps only that vault, the run removes the groups' role assignments on it, sets
`EaasState=PendingVaultDeletion` and `EaasRetryAfter=<today + 15 days>`, and ends `PENDING VAULT DELETION (run
deploy_cleanup_env again on or after <date>)`. Run it again with the same inputs on or after that date to finish. Until
then, a deploy of that app name in that tier is refused (`G-6`). dev and qa VMs have no backups, so they finish in one
run (`DESTROYED`). A rerun after the group is gone only finishes the clean-up (`CLEAN-UP FINISHED`).

**What remains afterwards:** the soft-deleted Key Vault for 7 days (prod 90; purge protection, so it is never purged or
recovered by the pipeline), the soft-deleted Log Analytics workspace for 14 days, possibly the Cosmos DB continuous
backups for 7 days (prod 30), the subscription deployment record `eaas-<tier>-<app>` and the activity log. A re-created
app gets a new instance ID and new names, so none of these block it.

**Prod protection:** after an app's first prod deploy, put a `CanNotDelete` lock on its resource group
(`az lock create --name eaas-prod-nodelete --lock-type CanNotDelete -g rg-prod-<app> --subscription <subscription-id>`).
A clean-up then stops with `Locks` until the owner removes the lock. While the lock exists, a deploy that must remove a
role assignment (after a group change) may fail at the access clean-up; lift the lock for that run. Never lock the
restore-point groups `rg-prod-<app>-rp-<n>`: Azure Backup does not support locks there.

## Notes for app teams

- **Code deployment:** the web and function apps accept deployments with Entra ID only (basic authentication is off),
  and their deployment (SCM) sites follow the same access rules as the apps. In dev, qa and uat, deploy from an address
  in `ALLOWED_IP_RANGES` or from a runner inside the VNet; GitHub-hosted runners are not in the list.
- **Calling the apps from inside the VNet:** in dev, qa and uat the web and function apps admit only `ALLOWED_IP_RANGES`,
  `snet-appgw` and (uat) Front Door, so VMs, AKS and container apps cannot call their public endpoints.
- **Container apps:** the environment is internal in every tier. An app with external ingress is reachable from the
  VNet, for example from the manual Application Gateway, never directly from the internet; an app with internal ingress
  only from other apps in the environment.
- **Function app:** .NET 10 isolated worker on Flex Consumption, up to 40 instances of 2 GB; other languages need a code
  change. In prod it is zone-redundant, so it keeps at least two always-ready instances.
- **Identities:** the apps get `AZURE_CLIENT_ID` = the workload identity `id-<app>-<tier>`, which holds the data roles.
  The web app's runtime stack is left to the team.
- **Redis** (Azure Managed Redis) uses the OSS cluster policy, so clients must be cluster-aware; TLS on port 10000 and
  Entra tokens only.
- **PostgreSQL** planned maintenance runs on Sundays from 01:00 UTC.

## Upkeep

- **AKS version:** all four tier files pin Kubernetes `1.36`; AKS support for 1.36 ends in June 2027. Before then, raise
  it in all four files together, one minor version per deploy (AKS cannot skip minor versions), and deploy each app.
  Never lower it: AKS refuses downgrades. The `patch` upgrade channel keeps patch versions current.
- **PSRule exceptions** in `.ps-rule/Suppression.Rule.yaml` expire on 2027-06-30, and CI fails after that date. Review
  each group before then, and renew or remove it.
- **Changing a size or SKU:** edit the tier file and deploy each app of that tier. Deployments are incremental: a
  resource removed from a template is not deleted, so delete it by hand. Create-time settings (AKS node group, Key
  Vault retention, Data Lake hierarchical namespace, zones, Databricks VNet injection, vault redundancy, PostgreSQL geo
  backup) need the app to be removed and deployed again.
- **PostgreSQL storage** grows on its own (autogrow) and can never shrink. The tier files set 32 GB for a new server;
  for an existing one the deploy script reads the allocated size and the template sends the larger of the two, so a
  redeploy never asks Azure to shrink it.
- **App settings:** every deploy replaces the app settings of the web and function apps with the module's list
  (Application Insights and the workload identity's client ID). Teams keep their own settings in their own release
  pipeline or as Key Vault references, and re-apply them after an EaaS deploy. Function triggers must use identity-based
  connections (`<connection>__credential=managedidentity` and `<connection>__clientId=<workload client ID>`).
- **Tool versions:** Bicep is pinned in `.github/actions/setup-bicep/action.yml` (version and SHA-256); actionlint,
  zizmor, TruffleHog and the PSRule modules in `.github/workflows/ci.yml`. Dependabot updates the pinned actions.
- **Setup changes:**
  - Removing an entry from `setup/policies.json` does not delete its assignment: `az policy assignment delete --name
    <eaas-...> --scope /subscriptions/<subscription-id>`.
  - `-AllowedIpRanges` and `-AlertEmail` left out keep their current values. Rerunning setup with `-AlertEmail ''`
    removes `ALERT_EMAIL` but leaves the existing action group and the two tamper alerts: delete them by hand after
    lifting the lock.
  - If `rg-<tier>-eaas-platform` or the deploy identity is ever re-created, delete the old identity's two subscription
    role assignments (description `eaas-setup`) first.
  - If you lift the ReadOnly lock by hand, rerun setup to restore it.
  - With `-AlertEmail`, every setup run causes tamper-alert e-mails (the lock, Defender, the deploy identity's federated
    credential and the activity-log export); they are expected. The federated-credential alert also fires when a team
    adds a credential to one of its identities, for example for AKS workload identity: check its issuer and subject.

## Moving a tier from the sandbox to its own subscription

1. Remove the tier's sandbox apps with `deploy_cleanup_env` (plan, then destroy) while the GitHub environment still
   points at the sandbox.
2. Run setup for the tier against its own subscription, without `-Sandbox`. It overwrites `AZURE_*` and `DB_ADMIN_*` in
   the GitHub environment.
3. In the sandbox, by hand:
   - remove the tier from the tag: `az tag update --resource-id /subscriptions/<sandbox-id> --operation Merge
     --tags EaasTier=<remaining tiers, comma-separated, no spaces>`;
   - delete the two subscription role assignments of `id-eaas-deploy-<tier>` (description `eaas-setup`);
   - delete the subscription diagnostic setting `eaas-activity-log-<tier>`;
   - remove the lock `eaas-platform-readonly`, then delete `rg-<tier>-eaas-platform`.

A subscription that had a dedicated setup refuses `-Sandbox` until its `eaas-*` policy assignments are deleted (setup
prints the command); Defender plans stay on until they are set back to Free by hand. To turn a sandbox into a dedicated
subscription, set the `EaasTier` tag to that one tier first.

## The old single-app design

The previous design left resources in the sandbox subscription and settings in GitHub. Remove them in this order:

1. **`rg-dev-eaasdemo`** (deployed by the old templates; its VMs have credentials nobody holds): delete it before the
   first new dev deploy, because it uses quota:
   `az group delete -n rg-dev-eaasdemo --subscription <subscription-id> --yes`. Check that `rg-dev-eaasdemo-aks-nodes`
   and `rg-dev-eaasdemo-cae-infra` are gone. Its vault stays soft-deleted for 7 days and its workspace for 14 days;
   that is harmless. `deploy_cleanup_env` refuses this group on purpose (it is not tagged `ManagedBy=EaaS`).
2. **Old GitHub variables and secrets:** setup with `-RemoveLegacySettings` deletes them and prints each one: the
   repository variables `APP_NAME`, `AZURE_LOCATION`, `COST_CENTER`, `OWNER` and `DEPLOY_DEV_ON_PUSH`, the old variables
   at repository or environment level (`ENTRA_ADMIN_*`, `VM_ADMIN_USERNAME`, `VM_SSH_PUBLIC_KEY`, `FABRIC_ADMINS`,
   `PUBLIC_DNS_ZONE_NAME`, `CONTAINER_APP_IMAGE`, `BUDGET_*`) and the `VM_ADMIN_PASSWORD` secret of each environment.
   It keeps a repository-level `ALLOWED_IP_RANGES`. GitHub falls back to a repository variable when an environment has
   no variable of that name, so setup stops when a tier would inherit it that way; delete it by hand
   (`gh variable delete ALLOWED_IP_RANGES --repo <owner>/<repo>`).
3. **Old deploy identities** `id-github-eaasdemo-<env>` in the resource groups `rg-<env>-eaasdemo-cicd`, before the
   first setup run; nothing in this design uses them. Their federated credentials trust exactly the subjects of the new
   deploy identities, so until they are gone a workflow in GitHub environment `<env>` could sign in with their wider
   rights. First delete their role assignments in the subscription (`az role assignment list --assignee-object-id
   <principal-id> --all -o table`, then `az role assignment delete --ids <assignment id>`), because deleting an
   identity first leaves orphaned assignments. Then delete the four resource groups; the identities and their federated
   credentials go with them (the README sandbox runbook has the commands). Delete the custom role
   `EaaS Resource Lock Operator (<subscription-id>)` if it exists: `az role definition delete --name
   "EaaS Resource Lock Operator (<subscription-id>)" --scope /subscriptions/<subscription-id>`.
   Setup warns while another identity trusts the subject of its tier.
4. **The unused app registration from the first experiments** (`<app registration name>`): the owner's call. Inspect
   its owners, secrets, certificates, federated credentials (`az ad app credential list --id <app-id>`,
   `az ad app federated-credential list --id <app-id>`) and role assignments
   (`az role assignment list --assignee <app-id> --all`), then delete it (`az ad app delete --id <app-id>`; Entra keeps
   it restorable for 30 days). Do not reuse it.
5. **Local SSH key files** of the old design (`~/.ssh/eaas-eaasdemo-<env>` and `.pub`): delete them.
6. **`NetworkWatcherRG`:** leave it; Azure uses it for every VNet in the region.
