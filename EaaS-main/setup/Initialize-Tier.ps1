#Requires -Version 7.4
<#
.SYNOPSIS
  One-time setup of one EaaS tier in a subscription, run by the platform owner by hand (never by the pipeline).

.DESCRIPTION
  Checks the subscription, the sign-ins and the optional PIM groups; registers resource providers and EncryptionAtHost;
  deploys tier-baseline.bicep behind the ReadOnly lock eaas-platform-readonly; tags the subscription EaasTier; creates the
  GitHub environment <tier> with its variables; prints quota usage. Needs Owner on the subscription (az login) and admin
  on the repository (gh auth login). Safe to rerun; prints every change; creates no secrets.

  Each run writes the tier variables from its parameters, so rerun with the same parameters. -AdminGroupId and
  -ReaderGroupId left out remove PIM_ADMIN_GROUP_ID and PIM_READER_GROUP_ID (and the database admin becomes the signed-in
  user). -AllowedIpRanges and -AlertEmail left out keep the environment's current value; pass '' to remove it.
  Setup stops before changing anything when a repository variable of the same name would fill a tier variable that the
  environment leaves empty, or warns when another identity trusts the same GitHub subject.

.EXAMPLE
  # Sandbox: one test subscription for several tiers (run once per tier). Also removes the old single-app settings.
  pwsh setup/Initialize-Tier.ps1 -Tier dev -Sandbox -RemoveLegacySettings -SubscriptionId <guid> `
    -SubscriptionName '<display name>' -Location eastus -GitHubRepository <owner>/<repo> -AllowedIpRanges 203.0.113.0/24

.EXAMPLE
  # A dedicated tier subscription with PIM groups.
  pwsh setup/Initialize-Tier.ps1 -Tier prod -SubscriptionId <guid> -SubscriptionName '<display name>' -Location eastus `
    -GitHubRepository <owner>/<repo> -AdminGroupId <guid> -ReaderGroupId <guid> -AlertEmail <mailbox>
#>
[CmdletBinding()]
param(
  # Tier to set up: dev, qa, uat or prod.
  [Parameter(Mandatory)][ValidateSet('dev', 'qa', 'uat', 'prod')][string]$Tier,
  # Target subscription; the script never relies on the Azure CLI default subscription.
  [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')][string]$SubscriptionId,
  # Display name of that subscription; setup stops when it does not match.
  [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SubscriptionName,
  # Region of the tier's resources, for example eastus (in a dedicated subscription also the only region policy allows).
  [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]{2,30}$', Options = 'None')][string]$Location,
  # The GitHub repository that runs the workflows, as owner/repo.
  [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$')][string]$GitHubRepository,
  # Optional tier admin group (PIM for Groups): roles on every app resource group, and the database admin.
  # Left out: no admin group gets roles, and the database admin is the signed-in user.
  [ValidatePattern('^$|^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')][string]$AdminGroupId = '',
  # Optional tier reader group (PIM for Groups).
  [ValidatePattern('^$|^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')][string]$ReaderGroupId = '',
  # dev, qa, uat: comma list of public operator ranges ('' = closed). Left out: the current value stays.
  [string]$AllowedIpRanges = '',
  # Mailbox for the tamper alerts and the apps' action groups ('' = no alerts). Left out: the current value stays.
  [ValidatePattern('^$|^[^@\s,]+@[^@\s,]+\.[A-Za-z]{2,}$')][string]$AlertEmail = '',
  # A test subscription that hosts several tiers: adds the tier to the EaasTier tag and skips the policy assignments
  # and Defender plans (each tier's Deny policies would apply to every tier there; Defender plans cost money).
  [switch]$Sandbox,
  # Also delete the GitHub variables and secrets of the old single-app design (repository and the four environments).
  [switch]$RemoveLegacySettings
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot '..' 'scripts' 'EaaS.psm1') -Force   # ConvertTo-EaasAllowedRanges

$keepRanges = -not $PSBoundParameters.ContainsKey('AllowedIpRanges')   # left out: ALLOWED_IP_RANGES stays as it is
$keepAlertEmail = -not $PSBoundParameters.ContainsKey('AlertEmail')     # left out: ALERT_EMAIL stays as it is
$Tier = $Tier.ToLowerInvariant()
$SubscriptionId = $SubscriptionId.ToLowerInvariant()
$AdminGroupId = $AdminGroupId.ToLowerInvariant()
$ReaderGroupId = $ReaderGroupId.ToLowerInvariant()
$dedicated = -not $Sandbox   # one tier per subscription, with policies and Defender plans
$tiers = 'dev', 'qa', 'uat', 'prod'
$platformRg = "rg-$Tier-eaas-platform"
$lockName = 'eaas-platform-readonly'
$sub = @('--subscription', $SubscriptionId)
$providers = @('Network', 'Compute', 'Storage', 'KeyVault', 'Sql', 'SqlVirtualMachine', 'DBforPostgreSQL', 'DocumentDB', 'Cache',
  'ContainerService', 'ContainerRegistry', 'App', 'Web', 'Logic', 'EventGrid', 'ServiceBus', 'CognitiveServices', 'Cdn',
  'Databricks', 'DataFactory', 'OperationalInsights', 'Insights', 'AlertsManagement', 'RecoveryServices', 'ManagedIdentity',
  'DevTestLab', 'Security', 'PolicyInsights') | ForEach-Object { "Microsoft.$_" }
$quotaNames = @('cores', 'standardDSv5Family', 'standardESv5Family', 'PublicIPAddresses', 'StandardSkuPublicIpAddresses', 'VirtualNetworks')
# GitHub settings of the old single-app design. -RemoveLegacySettings deletes them from the repository and from each tier
# environment; AZURE_LOCATION only from the repository (it is an environment variable now). Never in these lists:
# AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID and ALLOWED_IP_RANGES, which the current design uses.
$legacyVariables = @('APP_NAME', 'COST_CENTER', 'OWNER', 'DEPLOY_DEV_ON_PUSH', 'ENTRA_ADMIN_OBJECT_ID', 'ENTRA_ADMIN_NAME',
  'ENTRA_ADMIN_PRINCIPAL_TYPE', 'VM_ADMIN_USERNAME', 'VM_SSH_PUBLIC_KEY', 'FABRIC_ADMINS', 'PUBLIC_DNS_ZONE_NAME',
  'CONTAINER_APP_IMAGE', 'BUDGET_AMOUNT', 'BUDGET_CONTACT_EMAILS')
$legacySecrets = @('VM_ADMIN_PASSWORD')

function Invoke-Tool {
  # Runs az, gh or bicep and returns stdout. A non-zero exit throws (naming only the first two arguments) or, with
  # -AllowFailure, returns $null. -InputText goes to stdin.
  param([Parameter(Mandatory)][string]$Tool, [Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments,
    [string]$InputText, [switch]$AllowFailure)
  $errFile = [IO.Path]::GetTempFileName()
  try {
    $out = if ($PSBoundParameters.ContainsKey('InputText')) { $InputText | & $Tool @Arguments 2>$errFile }
    else { & $Tool @Arguments 2>$errFile }
    $code = $LASTEXITCODE
    $err = [IO.File]::ReadAllText($errFile).Trim()
  }
  finally { [IO.File]::Delete($errFile) }
  if ($code -eq 0) { return (@($out) -join "`n") }
  if ($AllowFailure) { return $null }
  throw "$Tool $(($Arguments | Select-Object -First 2) -join ' ') failed (exit $code): $err"
}
# Plain functions on purpose: $args passes options such as -o or --name through unchanged.
function Invoke-Az { Invoke-Tool 'az' (@($args) + '--only-show-errors') }
function Invoke-Gh { Invoke-Tool 'gh' @($args) }
function Get-GhNames {
  # The names that 'gh variable list' or 'gh secret list' (with the arguments in $args) returns.
  return @(Invoke-Tool 'gh' (@($args) + @('--json', 'name')) | ConvertFrom-Json | Where-Object { $_ } | ForEach-Object { $_.name })
}
function Send-GhApi([string]$Method, [string]$Path, [string]$Body) {
  Invoke-Tool 'gh' @('api', '--method', $Method, $Path, '--input', '-') -InputText $Body | Out-Null
}
function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }
function Write-Change([string]$Text) { Write-Host "  + $Text" -ForegroundColor Green }
function Write-Removal([string]$Text) { Write-Host "  - $Text" -ForegroundColor Yellow }

function Get-PimGroup([string]$Id, [string]$Label) {
  # PIM for Groups needs a cloud-only security group with assigned membership.
  $group = Invoke-Az ad group show --group $Id -o json | ConvertFrom-Json -AsHashtable
  if ($group['securityEnabled'] -ne $true) { throw "$Label group $Id is not a security group." }
  if (@($group['groupTypes']) -contains 'DynamicMembership') { throw "$Label group $Id has dynamic membership." }
  if ($group['onPremisesSyncEnabled'] -eq $true) { throw "$Label group $Id is synced from on-premises." }
  Write-Host "  $Label group: $($group['displayName']) ($Id)"
  return $group
}

function Remove-LegacySettings([string]$Slug) {
  # Deletes the old settings that exist, printing each one, and returns how many it deleted.
  $removed = 0
  $names = Get-GhNames variable list --repo $Slug
  foreach ($name in $legacyVariables + 'AZURE_LOCATION' | Where-Object { $_ -in $names }) {
    Invoke-Gh variable delete $name --repo $Slug | Out-Null
    Write-Removal "repository variable $name"
    $removed++
  }
  $response = Invoke-Gh api "repos/$Slug/environments?per_page=100" | ConvertFrom-Json -AsHashtable
  $environments = @($response['environments'] | Where-Object { $_ } | ForEach-Object { $_['name'] })
  foreach ($environment in $tiers | Where-Object { $_ -in $environments }) {
    $names = Get-GhNames variable list --env $environment --repo $Slug
    foreach ($name in $legacyVariables | Where-Object { $_ -in $names }) {
      Invoke-Gh variable delete $name --env $environment --repo $Slug | Out-Null
      Write-Removal "variable $name of environment $environment"
      $removed++
    }
    $names = Get-GhNames secret list --env $environment --repo $Slug
    foreach ($name in $legacySecrets | Where-Object { $_ -in $names }) {
      Invoke-Gh secret delete $name --env $environment --repo $Slug | Out-Null
      Write-Removal "secret $name of environment $environment"
      $removed++
    }
  }
  return $removed
}

try {
  # Inputs, by the rules of the tier variables, before anything is read or changed.
  foreach ($id in @($AdminGroupId, $ReaderGroupId) | Where-Object { $_ }) {
    if ([guid]$id -eq [guid]::Empty) { throw "Group ID $id is the all-zero GUID." }
  }
  if ($ReaderGroupId -and $ReaderGroupId -eq $AdminGroupId) { throw '-ReaderGroupId must differ from -AdminGroupId.' }
  $ranges = ConvertTo-EaasAllowedRanges $AllowedIpRanges   # the pipeline's own rule: public, /16-/32, at most 20
  if ($Tier -eq 'prod' -and $ranges) { throw '-AllowedIpRanges is not used in prod (private endpoints).' }

  # Sign-ins, then the subscription: selected explicitly, and only when its display name matches.
  foreach ($tool in 'az', 'gh') {
    if (-not (Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue)) { throw "$tool is required." }
  }
  if ($null -eq (Invoke-Tool 'gh' @('auth', 'status', '--hostname', 'github.com') -AllowFailure)) { throw 'Run gh auth login first.' }
  Write-Step "Subscription $SubscriptionId"
  $account = Invoke-Tool 'az' @('account', 'show', '--subscription', $SubscriptionId, '-o', 'json', '--only-show-errors') -AllowFailure
  if (-not $account) { throw "The Azure CLI does not see subscription ${SubscriptionId}: run az login, or check -SubscriptionId." }
  $account = $account | ConvertFrom-Json
  if ($account.name -cne $SubscriptionName) {
    throw "Subscription $SubscriptionId is named '$($account.name)', not '$SubscriptionName'. Nothing was changed."
  }
  Invoke-Az account set @sub | Out-Null   # also points the az ad calls below at this subscription's tenant
  Write-Host "  $($account.name), tenant $($account.tenantId)"

  # The pipeline's subscription guard (G-3) accepts the tiers listed in the EaasTier tag.
  $tagNow = [string](Invoke-Az tag list --resource-id "/subscriptions/$SubscriptionId" --query properties.tags.EaasTier -o tsv)
  $tagTiers = @($tagNow -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($Sandbox) {
    # The policy assignments of a dedicated tier subscription would apply to every tier hosted here.
    $assigned = @((Invoke-Az policy assignment list @sub --query '[].name' -o tsv) -split "`n" | Where-Object { $_ -like 'eaas-*' })
    if ($assigned) {
      throw ("The subscription has $($assigned.Count) EaaS policy assignments of a dedicated tier subscription, such as " +
        "$($assigned[0]). Delete them before using it as a sandbox:`n" +
        "  az policy assignment delete --name <name> --scope /subscriptions/$SubscriptionId")
    }
    $tagWanted = @($tiers | Where-Object { $_ -eq $Tier -or $_ -in $tagTiers }) -join ','   # this tier joins the others
  }
  elseif ($tagTiers -and ($tagTiers.Count -gt 1 -or $tagTiers[0] -ne $Tier)) {
    throw ("The subscription is tagged EaasTier=$tagNow, and a dedicated tier subscription hosts one tier. " +
      'For a shared test subscription, rerun with -Sandbox.')
  }
  else { $tagWanted = $Tier }
  Write-Host "  EaasTier tag: $(if ($tagNow) { $tagNow } else { 'not set' })"

  # The OIDC subject in GitHub's immutable format, built from the owner and repository IDs.
  Write-Step "GitHub repository $GitHubRepository"
  $repo = Invoke-Gh api "repos/$GitHubRepository" | ConvertFrom-Json
  $slug = "$($repo.owner.login)/$($repo.name)"   # GitHub's casing: Entra compares the subject case-sensitively
  $prefix = "repo:$($repo.owner.login)@$($repo.owner.id)/$($repo.name)@$($repo.id)"
  $custom = Invoke-Tool 'gh' @('api', "repos/$slug/actions/oidc/customization/sub") -AllowFailure
  if ($custom) {
    $custom = $custom | ConvertFrom-Json -AsHashtable
    $claimKeys = @($custom['include_claim_keys'] | Where-Object { $_ }) -join ','
    if ($custom['use_default'] -eq $false -and $claimKeys -ne 'repo,context') {
      throw "Custom OIDC subject template ($claimKeys). Reset: gh api -X PUT repos/$slug/actions/oidc/customization/sub -F use_default=true"
    }
    # The prefix GitHub reports is what its tokens carry; only when it reports none does use_immutable_subject decide.
    $reported = ([string]$custom['sub_claim_prefix']).TrimEnd(':')
    if ($reported -and $reported -notlike 'repo:*') { $reported = "repo:$reported" }
    if ($reported) {
      if ($reported -cne $prefix) { throw "GitHub reports the subject prefix '$reported'; expected '$prefix'." }
    }
    elseif ($custom['use_immutable_subject'] -eq $false) { throw 'The repository uses the classic OIDC subject; EaaS needs the immutable one.' }
  }
  $subject = "${prefix}:environment:$Tier"
  Write-Host "  OIDC subject: $subject"

  # The environment's variables now (none before the first run): -AllowedIpRanges and -AlertEmail left out keep theirs.
  $envPath = "repos/$slug/environments/$Tier"
  $environment = Invoke-Tool 'gh' @('api', $envPath) -AllowFailure
  $current = @{}
  if ($environment) {
    Invoke-Gh variable list --env $Tier --repo $slug --json 'name,value' | ConvertFrom-Json | ForEach-Object { $current[$_.name] = [string]$_.value }
  }
  $rangesValue = if ($Tier -eq 'prod') { '' } elseif ($keepRanges) { [string]$current['ALLOWED_IP_RANGES'] } else { $ranges -join ',' }
  $alertValue = if ($keepAlertEmail) { [string]$current['ALERT_EMAIL'] } else { $AlertEmail }
  if ($keepRanges -and $rangesValue) { $null = ConvertTo-EaasAllowedRanges $rangesValue; Write-Host "  ALLOWED_IP_RANGES kept: $rangesValue" }
  if ($keepAlertEmail -and $alertValue) {
    if (-not (Test-EaasValue Email $alertValue)) { throw "ALERT_EMAIL of environment $Tier is not one e-mail address: pass -AlertEmail." }
    Write-Host "  ALERT_EMAIL kept: $alertValue"
  }

  # GitHub fills a variable that the environment leaves empty from the repository (or organisation) variable of the same
  # name, such as an ALLOWED_IP_RANGES of the old design. Stop before anything changes instead of inheriting it silently.
  $orgVariables = Invoke-Tool 'gh' @('api', '--paginate', "repos/$slug/actions/organization-variables", '--jq', '.variables[].name') -AllowFailure
  $inherited = @(Get-GhNames variable list --repo $slug) + @(([string]$orgVariables) -split "`n" | Where-Object { $_ })
  $optional = [ordered]@{ PIM_ADMIN_GROUP_ID = $AdminGroupId; PIM_READER_GROUP_ID = $ReaderGroupId; ALERT_EMAIL = $alertValue }
  if ($Tier -ne 'prod') { $optional['ALLOWED_IP_RANGES'] = $rangesValue }   # the prod deploy never reads it
  $shadowed = @($optional.Keys | Where-Object { -not $optional[$_] -and $_ -in $inherited })
  if ($shadowed) {
    throw ("Repository or organisation variable(s) $($shadowed -join ', ') would apply to environment $Tier, which leaves them " +
      "empty. Delete them (gh variable delete <name> --repo $slug; an organisation variable with --org <org>) or pass " +
      'the matching parameter, then rerun. Nothing was changed.')
  }

  # Another managed identity that trusts this subject (such as an old id-github-<app>-<tier>) would let a job of the
  # environment sign in with that identity's rights instead (README, Test in a sandbox). The apps' own identities
  # (ManagedBy=EaaS) and the AKS node groups' identities are skipped to keep the check short.
  # The filters run here, not in --query: on Windows, az is a batch file that cmd.exe parses. A subscription that has
  # never used managed identities may not list them yet (provider not registered): then there is nothing to check.
  $identities = Invoke-Tool 'az' @('identity', 'list', '--subscription', $SubscriptionId, '--query',
    '[].{name:name, group:resourceGroup, managedBy:tags.ManagedBy}', '-o', 'json', '--only-show-errors') -AllowFailure
  $candidates = @($identities | Where-Object { $_ } | ConvertFrom-Json |
      Where-Object { $_.name -ne "id-eaas-deploy-$Tier" -and $_.managedBy -ne 'EaaS' -and $_.group -notlike '*-aks-nodes' })
  $trusting = @(foreach ($identity in $candidates) {
      $subjects = Invoke-Tool 'az' @('identity', 'federated-credential', 'list', '--identity-name', $identity.name,
        '--resource-group', $identity.group, '--subscription', $SubscriptionId, '--query', '[].subject', '-o', 'tsv',
        '--only-show-errors') -AllowFailure
      if ($subject -cin @(([string]$subjects) -split "`n" | ForEach-Object Trim)) { "$($identity.group)/$($identity.name)" }
    })
  if ($trusting) {
    Write-Warning ("Other identities trust ${subject}: $($trusting -join ', '). A job of environment $Tier can sign in as them too. " +
      'Delete their role assignments and then the identities (docs/OPERATIONS.md, The old single-app design).')
  }

  # Access: the optional PIM groups, and the database admin (the admin group, or the signed-in user until groups exist).
  Write-Step 'Access'
  if ($AdminGroupId) {
    $group = Get-PimGroup $AdminGroupId 'Admin'
    if ($Tier -eq 'prod' -and $group['isAssignableToRole'] -ne $true) { Write-Warning 'The prod admin group is not role-assignable.' }
    $dbAdmin = @{ Id = $AdminGroupId; Name = [string]$group['displayName']; Type = 'Group' }
  }
  else {
    $me = Invoke-Tool 'az' @('ad', 'signed-in-user', 'show', '-o', 'json', '--only-show-errors') -AllowFailure
    if (-not $me) { throw 'The Azure CLI is not signed in as a user (a service principal?): pass -AdminGroupId.' }
    $me = $me | ConvertFrom-Json -AsHashtable
    $dbAdmin = @{ Id = ([guid]$me['id']).ToString(); Name = [string]$me['userPrincipalName']; Type = 'User' }
    Write-Host '  no admin group: no group gets roles on the app resource groups (later: rerun the full setup command with -AdminGroupId)'
  }
  if ($dbAdmin.Name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 ._@''-]{0,127}$') {
    $fix = if ($AdminGroupId) { 'rename the group' } else { 'pass -AdminGroupId (a guest account has #EXT# in its name)' }
    throw "'$($dbAdmin.Name)' cannot be DB_ADMIN_NAME (letters, digits, space . _ @ ' - only): $fix."
  }
  Write-Host "  database admin of Azure SQL and PostgreSQL: $($dbAdmin.Name) ($($dbAdmin.Type) $($dbAdmin.Id))"
  if ($ReaderGroupId) { Get-PimGroup $ReaderGroupId 'Reader' | Out-Null }

  # Resource providers (registration finishes in the background) and the encryption-at-host feature.
  Write-Step 'Resource providers'
  $states = @{}
  Invoke-Az provider list @sub --query '[].{n:namespace,s:registrationState}' -o json | ConvertFrom-Json |
    ForEach-Object { $states[$_.n] = $_.s }
  $missing = @($providers | Where-Object { $states[$_] -ne 'Registered' })
  foreach ($ns in $missing) { Invoke-Az provider register --namespace $ns @sub | Out-Null; Write-Change "registering $ns" }
  Write-Host "  $($providers.Count - $missing.Count) of $($providers.Count) providers were already registered"
  $feature = @('--namespace', 'Microsoft.Compute', '--name', 'EncryptionAtHost') + $sub
  if ((Invoke-Az feature show @feature --query properties.state -o tsv) -ne 'Registered') {
    Invoke-Az feature register @feature | Out-Null
    Write-Change 'registering feature Microsoft.Compute/EncryptionAtHost (waiting until Registered)'
    $deadline = (Get-Date).AddMinutes(30)
    while ((Invoke-Az feature show @feature --query properties.state -o tsv) -ne 'Registered') {
      if ((Get-Date) -gt $deadline) { throw 'EncryptionAtHost is still not Registered after 30 minutes: rerun setup later.' }
      Start-Sleep -Seconds 30
    }
    Invoke-Az provider register --namespace Microsoft.Compute @sub | Out-Null
    Write-Change 'registered Microsoft.Compute again so the feature takes effect'
  }
  else { Write-Host '  feature Microsoft.Compute/EncryptionAtHost is registered' }

  # The baseline. The ReadOnly lock is lifted only for the deployment and restored even when it fails.
  Write-Step "Baseline deployment eaas-setup-$Tier"
  if ($Sandbox) {
    Write-Host '  sandbox: no policy assignments and no Defender plans (each tier''s Deny policies would apply to every tier'
    Write-Host '  in this subscription, and Defender plans cost money)'
  }
  $work = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "eaas-setup-$([guid]::NewGuid())")).FullName
  try {
    $template = Join-Path $PSScriptRoot 'tier-baseline.bicep'
    if (Get-Command bicep -CommandType Application -ErrorAction SilentlyContinue) {
      # The Bicep on PATH (the version CI pins) compiles; az would use its own copy.
      Invoke-Tool 'bicep' @('build', $template, '--outfile', "$work/tier-baseline.json") | Out-Null
      $template = "$work/tier-baseline.json"
    }
    $parameters = @{
      tier = @{ value = $Tier }; location = @{ value = $Location }; oidcSubject = @{ value = $subject }
      alertEmail = @{ value = $alertValue }; assignPolicies = @{ value = $dedicated }; enableDefender = @{ value = $dedicated }
    }
    @{ '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
      contentVersion = '1.0.0.0'; parameters = $parameters } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$work/parameters.json"
    if ((Invoke-Az group exists --name $platformRg @sub) -eq 'true' -and
      @(Invoke-Az lock list --resource-group $platformRg @sub -o json | ConvertFrom-Json | Where-Object name -EQ $lockName).Count) {
      Invoke-Az lock delete --name $lockName --resource-group $platformRg @sub | Out-Null
      Write-Change "lifted lock $lockName for the deployment"
    }
    $deploy = { Invoke-Az deployment sub create --name "eaas-setup-$Tier" --location $Location --template-file $template `
        --parameters "@$work/parameters.json" @sub --query properties.outputs -o json }
    try { $raw = & $deploy }
    catch {
      # On the first run the platform resource group is brand new, and Azure can report it as missing for a moment
      # (ResourceGroupNotFound). One retry covers that; every other error stops setup as before.
      if ($_.Exception.Message -notmatch 'ResourceGroupNotFound') { throw }
      Write-Host '  the new resource group was not visible yet (ResourceGroupNotFound): retrying in 60 seconds'
      Start-Sleep -Seconds 60
      $raw = & $deploy
    }
    $outputs = $raw | ConvertFrom-Json
    $clientId = [string]$outputs.deployClientId.value
    $what = if ($dedicated) { 'roles, policies, Defender plans, activity-log export' } else { 'roles, activity-log export' }
    Write-Change "baseline deployed: id-eaas-deploy-$Tier (client ID $clientId), $what"
  }
  finally {
    # Without the lock, the identity's subscription-wide Contributor could add a federated credential to itself.
    if ((Invoke-Az group exists --name $platformRg @sub) -eq 'true') {
      Invoke-Az lock create --name $lockName --lock-type ReadOnly --resource-group $platformRg @sub `
        --notes 'EaaS setup: keeps the deploy identity and its federated credential unchanged' | Out-Null
      Write-Change "lock $lockName (ReadOnly) on $platformRg"
    }
    Remove-Item -LiteralPath $work -Recurse -Force
  }

  # The tag the subscription guard reads, written after the baseline so a failed setup leaves it unchanged.
  if ($tagNow -ceq $tagWanted) { Write-Host "  subscription tag EaasTier=$tagWanted" }
  else {
    Invoke-Az tag update --resource-id "/subscriptions/$SubscriptionId" --operation Merge --tags "EaasTier=$tagWanted" | Out-Null
    Write-Change "subscription tag EaasTier=$tagWanted"
  }

  # GitHub environment, deployments from main only, and the tier variables (an empty value removes one).
  Write-Step "GitHub environment $Tier in $slug"
  if (-not $environment) {
    Send-GhApi PUT $envPath '{}'
    $environment = '{}'
    Write-Change "environment $Tier created"
  }
  $selectedBranchesSet = $false
  try {
    $branchPolicy = ($environment | ConvertFrom-Json -AsHashtable)['deployment_branch_policy']
    if (-not $branchPolicy -or $branchPolicy['custom_branch_policies'] -ne $true) {
      Send-GhApi PUT $envPath '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
      $selectedBranchesSet = $true
      Write-Change "environment $Tier accepts deployments from selected branches only"
    }
    $branches = Invoke-Gh api "$envPath/deployment-branch-policies" | ConvertFrom-Json -AsHashtable
    if (-not @($branches['branch_policies'] | Where-Object { $_ -and $_['name'] -eq 'main' -and $_['type'] -ne 'tag' }).Count) {
      Send-GhApi POST "$envPath/deployment-branch-policies" '{"name":"main","type":"branch"}'
      Write-Change 'branch policy: main'
    }
  }
  catch {
    # Some plans (a private repository on GitHub Free) refuse branch policies; the workflows refuse other branches anyway.
    # "Selected branches" without main would block every deployment, so that half-made policy is undone.
    if ($selectedBranchesSet) {
      Send-GhApi PUT $envPath '{"deployment_branch_policy":null}'
      Write-Removal "environment $Tier accepts deployments from any branch again"
    }
    Write-Warning ("GitHub did not accept the branch policy of environment ${Tier}: $($_.Exception.Message) " +
      'Setup goes on; the deploy workflows run from main only.')
  }
  $variables = [ordered]@{
    AZURE_CLIENT_ID       = $clientId
    AZURE_TENANT_ID       = ([string]$account.tenantId).ToLowerInvariant()
    AZURE_SUBSCRIPTION_ID = $SubscriptionId
    AZURE_LOCATION        = $Location
    DB_ADMIN_OBJECT_ID    = $dbAdmin.Id
    DB_ADMIN_NAME         = $dbAdmin.Name
    DB_ADMIN_TYPE         = $dbAdmin.Type
    PIM_ADMIN_GROUP_ID    = $AdminGroupId
    PIM_READER_GROUP_ID   = $ReaderGroupId
    ALLOWED_IP_RANGES     = $rangesValue
    ALERT_EMAIL           = $alertValue
  }
  $unchanged = 0
  foreach ($name in $variables.Keys) {
    $value = [string]$variables[$name]
    if ($value -ceq [string]$current[$name]) { $unchanged++ }
    elseif ($value) {
      Invoke-Gh variable set $name --env $Tier --repo $slug --body $value | Out-Null
      Write-Change "$name = $value"
    }
    else {
      Invoke-Gh variable delete $name --env $Tier --repo $slug | Out-Null
      Write-Removal "$name removed"
      if ($name -like 'PIM_*') { Write-Warning "The next deploy of each $Tier app removes the role assignments of the group in $name." }
      if ($name -eq 'ALLOWED_IP_RANGES' -and $Tier -ne 'prod') { Write-Warning "The next deploy of each $Tier app admits only the app's own subnets and NAT IP." }
    }
  }
  Write-Host "  $unchanged variables unchanged"
  $previousAdmin = [string]$current['DB_ADMIN_OBJECT_ID']
  if ($previousAdmin -and $previousAdmin -ne $dbAdmin.Id) {
    Write-Warning ("The next deploy of each $Tier app changes the database admin; PostgreSQL also keeps $previousAdmin " +
      'as an admin until you remove it.')
  }

  if ($RemoveLegacySettings) {
    Write-Step 'Legacy settings of the single-app design'
    $removed = Remove-LegacySettings $slug
    Write-Host "  $removed removed. The old deploy identities in Azure are not touched: remove them by hand (README)."
  }

  # Quota: public IPs and vCPUs bind first (README quota table).
  Write-Step "Quota in $Location"
  $usage = @(Invoke-Az network list-usages --location $Location @sub -o json | ConvertFrom-Json) +
    @(Invoke-Az vm list-usage --location $Location @sub -o json | ConvertFrom-Json)
  foreach ($u in $usage | Where-Object { $_.name.value -in $quotaNames }) {
    Write-Host ('  {0,-45} {1,6} of {2}' -f $u.name.localizedValue, $u.currentValue, $u.limit)
  }
  Write-Host '  Request before onboarding: public IPv4 100, vCPUs 100+ (prod 200+), AKS clusters 100, OpenAI 20K TPM per app.'
  if ($Sandbox) { Write-Host '  In a small sandbox, deploy one tier at a time.' }

  Write-Step "Done: id-eaas-deploy-$Tier trusts $subject"
  Write-Host '  Next steps, in the GitHub Actions tab:'
  Write-Host "  1. deploy_${Tier}: run it with action what-if first, then with action deploy."
  Write-Host '  2. deploy_cleanup_env: removes an app; run it with mode plan first, then with mode destroy.'
  if ($alertValue) { Write-Host '  Tamper-alert e-mails caused by this setup run are expected.' }
  exit 0
}
catch {
  Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
  exit 1
}
