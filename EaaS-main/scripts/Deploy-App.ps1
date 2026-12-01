#Requires -Version 7.4
# Deploys one app's resource group rg-<env>-<app> from environments/<env>.bicep (run by the deploy_<env> workflows).
# Steps: validate, guards, state probe, credentials, compile, What-If, deploy, access and firewall clean-up, approvals,
# job summary.
[CmdletBinding()]
param(
  # Validate the inputs and tier variables only, without Azure access (the workflow's validate job).
  [switch]$ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'EaaS.psm1') -Force

$repo = Split-Path -Parent $PSScriptRoot
$work = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$started = $lastLogin = Get-Date
$tier = $app = '?'
$status = 'FAILED'
$diagnostics = ''
# Job summary facts in display order; empty ones are left out.
$facts = [ordered]@{ Request = ''; Access = ''; Network = ''; Instance = ''; Credentials = ''; Checks = ''; 'What-If' = ''; Deploy = ''; Approvals = ''; Outside = '' }
$sections = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()
$tempFiles = [System.Collections.Generic.List[string]]::new()
$startedVms = @()

function Add-RunWarning([string]$Text) { $warnings.Add($Text); Write-EaasLog warning $Text }
function Format-Group([string]$Id) { if ($Id) { $Id } else { 'none' } }

function Get-FailedOperation {
  # The failed operations of one deployment (arguments: az deployment operation sub|group list ...).
  foreach ($p in @(Invoke-EaasAzJson @args | ForEach-Object { $_['properties'] } | Where-Object { $_['provisioningState'] -eq 'Failed' })) {
    $target = $p['targetResource'] ?? @{}
    [pscustomobject]@{ Id = [string]$target['id']; Text = "$($target['resourceType']) $($target['resourceName']): $(Format-EaasError $p['statusMessage'])" }
  }
}

function Approve-PrivateLink {
  # Approves each expected Private Link connection when it is the only Pending match and none is approved yet; anything
  # ambiguous stays Pending for a person to review. Polls up to 10 minutes; returns one line per connection.
  param([object[]]$Expected)
  $open = [System.Collections.Generic.List[object]]::new([object[]]$Expected)
  $report = [System.Collections.Generic.List[string]]::new()
  $deadline = (Get-Date).AddMinutes(10)
  while ($open.Count -and (Get-Date) -lt $deadline) {
    foreach ($item in @($open)) {
      $matching = @(Invoke-EaasAzJson network private-endpoint-connection list --id $item.Target | ForEach-Object {
          $connection = (Get-EaasField $_ 'privateLinkServiceConnectionState') ?? @{}
          # Front Door connections carry the request message; Data Factory ones come from an endpoint <factory>.<mpe>.
          $key = if ($item.ByMessage) { $connection['description'] } else { ([string]((Get-EaasField $_ 'privateEndpoint') ?? @{})['id'] -split '/')[-1] }
          if ($key -eq $item.Key) { [pscustomobject]@{ Id = $_['id']; Status = $connection['status'] } }
        })
      $pending = @($matching | Where-Object Status -EQ 'Pending')
      $approved = @($matching | Where-Object Status -EQ 'Approved')
      $result = if ($pending.Count -eq 1 -and -not $approved.Count) {
        # Front Door keeps its request message as the description, so a rerun recognises its own connection.
        $description = if ($item.ByMessage) { $item.Key } else { 'Approved by the EaaS deploy' }
        $null = Invoke-EaasAz network private-endpoint-connection approve --id $pending[0].Id --description $description
        'approved'
      }
      elseif ($pending.Count) { "$($pending.Count) pending and $($approved.Count) approved match; left Pending for review" }
      elseif ($approved.Count) { 'already approved' }
      if ($result) { $report.Add("$($item.Label): $result"); [void]$open.Remove($item) }
    }
    if ($open.Count) { Start-Sleep -Seconds 30 }
  }
  foreach ($item in $open) { $report.Add("$($item.Label): no connection request after 10 minutes; check the portal") }
  return $report
}

try {
  # 1. Inputs and tier variables (G-1), branch (G-2). Values are trimmed; GUIDs are lower-cased.
  $tier = Assert-EaasInput EAAS_TIER Tier -Required
  $app = Assert-EaasInput EAAS_APP App -Required
  $action = Assert-EaasInput EAAS_ACTION Action -Required
  $owner = Assert-EaasInput EAAS_OWNER Owner -Required
  $costCenter = Assert-EaasInput EAAS_COST_CENTER CostCenter -Required
  $teamAdminIn = Assert-EaasInput EAAS_TEAM_ADMIN_GROUP Group -Lower
  $teamReaderIn = Assert-EaasInput EAAS_TEAM_READER_GROUP Group -Lower
  $prefixIn = Assert-EaasInput EAAS_ADDRESS_PREFIX Prefix
  $originIn = Assert-EaasInput EAAS_ORIGIN_HOST Host
  $sub = Assert-EaasInput AZURE_SUBSCRIPTION_ID Guid -Required -Lower
  $null = Assert-EaasInput AZURE_CLIENT_ID Guid -Required -Lower
  $null = Assert-EaasInput AZURE_TENANT_ID Guid -Required -Lower
  $location = Assert-EaasInput AZURE_LOCATION Location -Required
  # The Entra admin of Azure SQL and PostgreSQL is required. The tier's PIM groups are optional: unset, no tier group
  # gets access to the app's resource group.
  $dbAdminId = Assert-EaasInput DB_ADMIN_OBJECT_ID Guid -Required -Lower
  $dbAdminName = Assert-EaasInput DB_ADMIN_NAME DbAdminName -Required
  $dbAdminType = Assert-EaasInput DB_ADMIN_TYPE DbAdminType -Required
  $tierAdmin = Assert-EaasInput PIM_ADMIN_GROUP_ID Guid -Lower
  $tierReader = Assert-EaasInput PIM_READER_GROUP_ID Guid -Lower
  $alertEmail = Assert-EaasInput ALERT_EMAIL Email
  $ranges = [string[]]@()
  if ($tier -ne 'prod') { $ranges = ConvertTo-EaasAllowedRanges (Get-EaasInput ALLOWED_IP_RANGES) }
  Assert-EaasGroups $tierAdmin $tierReader (Resolve-EaasSticky $teamAdminIn '') (Resolve-EaasSticky $teamReaderIn '')
  if ($prefixIn -and -not (Test-EaasPrefixInPool $tier $prefixIn)) { throw "[G-8] EAAS_ADDRESS_PREFIX $prefixIn is outside the $tier pool $(Get-EaasTierPool $tier)." }
  if ($originIn -and $tier -notin 'uat', 'prod') { throw '[G-1] EAAS_ORIGIN_HOST applies to uat and prod only (Front Door).' }
  if ($tier -eq 'prod' -and $action -eq 'deploy' -and (Get-EaasInput EAAS_CONFIRM) -cne "deploy-prod-$app") { throw "[G-1] A prod deploy needs confirm = deploy-prod-$app." }
  if ((Get-EaasInput GITHUB_REF) -cne 'refs/heads/main') { throw '[G-2] Deployments run only from main (GITHUB_REF must be refs/heads/main).' }
  $facts['Request'] = "app $app | owner $owner | cost center $costCenter | $(Get-EaasRunText)"
  if ($ValidateOnly) { Write-Host "Inputs and tier variables are valid ($tier, $app, $action)."; $status = 'VALID'; exit 0 }

  # 2. Subscription guard (G-3): the subscription tag EaasTier, set by setup, lists this tier.
  $null = Invoke-EaasAz account set --subscription $sub
  $subscriptionTiers = Invoke-EaasAz tag list --resource-id "/subscriptions/$sub" --query properties.tags.EaasTier -o tsv
  if (-not (Test-EaasTierTag $subscriptionTiers $tier)) {
    throw "[G-3] Subscription $sub is tagged EaasTier='$subscriptionTiers', which does not list '$tier': check AZURE_SUBSCRIPTION_ID or run setup."
  }
  $checks = @('subscription tag ok')

  # 3. Resource group: ownership (G-5), lifecycle (G-6), recorded request values (sticky inputs), running deployment (G-7).
  $rgName = "rg-$tier-$app"
  $rgId = "/subscriptions/$sub/resourceGroups/$rgName"
  $deployment = "eaas-$tier-$app"
  $rg = Invoke-EaasAzJson group show -n $rgName
  $tags = ConvertTo-EaasTags $(if ($rg) { $rg['tags'] })
  $resources = @()
  if ($rg) {
    if ($tags['ManagedBy'] -cne 'EaaS' -or $tags['Application'] -cne $app -or $tags['Environment'] -cne $tier) {
      throw "[G-5] $rgName exists but was not created by EaaS for $app in $tier (tags ManagedBy, Application, Environment)."
    }
    if ($tags['Owner'] -cne $owner) {
      throw "[G-5] App name $app is held by owner '$($tags['Owner'])'. A hand-over is deliberate: edit the Owner tag of $rgName in the portal, then rerun."
    }
    $resources = @(Invoke-EaasAzJson resource list -g $rgName --query '[].{type:type, name:name, id:id, tags:tags}')
    if ($tags['EaasState'] -in 'Deleting', 'PendingVaultDeletion') {
      $retryText = if ($tags['EaasRetryAfter']) { ", retry after $($tags['EaasRetryAfter'])" } else { '' }
      throw "[G-6] $rgName is being removed (EaasState $($tags['EaasState'])$retryText): finish with deploy_cleanup_env first."
    }
    if ($tags['EaasState'] -cne 'Active' -and ($tags['EaasState'] -or $resources.Count)) { throw "[G-6] $rgName has EaasState '$($tags['EaasState'])' instead of Active." }
    $checks += 'owner ok'
  }
  # A group without EaasState and without resources counts as a new app (G-6).
  $recorded = [bool]$tags['EaasState']
  if ($recorded -and ($tags['EaasInstance'] -cnotmatch '^[0-9a-f]{4}$' -or -not (Test-EaasPrefixInPool $tier $tags['EaasAddressPrefix']))) {
    throw "[G-6] The tag EaasInstance or EaasAddressPrefix of $rgName is missing or invalid; restore it from an earlier run's summary."
  }
  # The app's last subscription deployment records the request: its parameters hold the sticky values. Admin groups can
  # edit the resource group tags but not this record, so the record is the source and a tag must still match it (G-5).
  $recordQuery = '{state: properties.provisioningState, location: location, parameters: properties.parameters}'
  $last = Invoke-EaasAzJson deployment sub show -n $deployment --query $recordQuery
  $running = if ($last) { [string]$last['state'] } else { '' }
  if ($running -and $running -notin 'Succeeded', 'Failed', 'Canceled') { throw "[G-7] Deployment $deployment is still $running in Azure: rerun after it finishes." }
  # A new app (no EaasState) never uses the record: it may belong to an earlier app of the same name that was removed.
  $lastValues = @{}
  if ($recorded -and $last -and $last['parameters'] -is [System.Collections.IDictionary]) {
    foreach ($name in $last['parameters'].Keys) {
      $parameter = $last['parameters'][$name]
      if ($parameter -is [System.Collections.IDictionary]) { $lastValues[$name] = $parameter['value'] }
    }
  }
  $recordedTeamAdmin = [string]$lastValues['teamAdminGroupId']
  $teamAdmin = Resolve-EaasRecordedSticky $teamAdminIn $recordedTeamAdmin $tags['EaasTeamAdminGroup'] EaasTeamAdminGroup $rgName
  $teamReader = Resolve-EaasRecordedSticky $teamReaderIn ([string]$lastValues['teamReaderGroupId']) $tags['EaasTeamReaderGroup'] EaasTeamReaderGroup $rgName
  Assert-EaasGroups $tierAdmin $tierReader $teamAdmin $teamReader
  $adminGroups = [string[]]@(@($tierAdmin, $teamAdmin) | Where-Object { $_ })
  $readerGroups = [string[]]@(@($tierReader, $teamReader) | Where-Object { $_ })
  $originHost = if ($tier -in 'uat', 'prod') { Resolve-EaasRecordedSticky $originIn ([string]$lastValues['frontDoorOriginHost']) $tags['EaasOriginHost'] EaasOriginHost $rgName } else { '' }
  if ($originHost -eq 'none' -or -not (Test-EaasValue Host $originHost)) { throw "[G-6] The recorded origin host of $rgName is not a valid host name." }
  $facts['Checks'] = ($checks + "state $(if ($recorded) { 'existing' } else { 'new' })") -join ' | '
  $facts['Access'] = "admin: tier $(Format-Group $tierAdmin), team $(Format-Group $teamAdmin) | reader: tier $(Format-Group $tierReader), " +
    "team $(Format-Group $teamReader) | database admin: $dbAdminName ($dbAdminType)"
  # A new app deletes the record that an earlier app of the same name left in another region (AZURE_LOCATION changed
  # since): ARM refuses to reuse a deployment name in another location, What-If included. Deleting a record deletes no
  # resource. An existing app keeps its record, so its region cannot change (InvalidDeploymentLocation, as before).
  if (Test-EaasStaleRecord $recorded $last $location) {
    Write-Host "Deleting the old deployment record $deployment in $($last['location']) ..."
    $null = Invoke-EaasAz deployment sub delete -n $deployment
    $facts['Checks'] += " | old deployment record $deployment in $($last['location']) deleted"
  }

  # 4. Instance ID and address prefix (G-8). The app's own VNet does not count as another VNet.
  $instance = if ($recorded) { $tags['EaasInstance'] } else { New-EaasInstanceId }
  $otherPrefixes = [string[]]@(Invoke-EaasAzJson network vnet list --query '[].{id:id, prefixes:addressSpace.addressPrefixes}' |
      Where-Object { $_['id'] -notlike "$rgId/*" } | ForEach-Object { $_['prefixes'] } | Where-Object { $_ })
  if ($recorded -and $prefixIn -and $prefixIn -ne $tags['EaasAddressPrefix']) {
    throw "[G-8] The address prefix of $app is $($tags['EaasAddressPrefix']) and cannot change (input $prefixIn)."
  }
  if (-not $recorded -and $prefixIn -and (Get-EaasOverlap $prefixIn $otherPrefixes).Count) {
    throw "[G-8] $prefixIn overlaps another VNet in the subscription: leave address_prefix empty or choose another /20."
  }
  $prefix, $prefixSource = if ($recorded) { $tags['EaasAddressPrefix'], 'recorded' } elseif ($prefixIn) { $prefixIn, 'input' }
  else { (Get-EaasFreePrefix $tier $otherPrefixes), 'automatic' }
  $overlaps = Get-EaasOverlap $prefix $otherPrefixes
  if ($overlaps.Count) { Add-RunWarning "Address prefix $prefix overlaps other VNets ($($overlaps -join ', ')): re-create one of the apps before connecting VNets." }
  $facts['Network'] = "$prefix ($prefixSource)"
  # A What-If of a new app records nothing, so the deploy run draws its own ID and the names that end in it differ.
  $facts['Instance'] = "$instance ($(if ($recorded) { 'recorded' } elseif ($action -eq 'what-if') { 'new, provisional: the deploy run draws its own' } else { 'new' }))"

  # 5. One probe of the group: create-once resources, the PostgreSQL storage size and the VM roles present (tag EaasVm).
  $nsgType = 'Microsoft.Network/networkSecurityGroups'
  $postgres = @($resources | Where-Object { $_['type'] -eq 'Microsoft.DBforPostgreSQL/flexibleServers' -and $_['name'] -eq "psql-$app-$tier-$instance" })
  $existing = [ordered]@{
    logicApp          = [bool]@($resources | Where-Object { $_['type'] -eq 'Microsoft.Logic/workflows' }).Count
    databricksNsg     = [bool]@($resources | Where-Object { $_['type'] -eq $nsgType -and $_['name'] -eq "nsg-dbw-$app-$tier" }).Count
    appGwNsg          = [bool]@($resources | Where-Object { $_['type'] -eq $nsgType -and $_['name'] -eq "nsg-appgw-$app-$tier" }).Count
    # Autogrow may have raised the storage, which can never shrink: the template never asks for less (0 = no server yet).
    postgresStorageGb = if ($postgres.Count) { [int](Invoke-EaasAz resource show --ids $postgres[0]['id'] --query properties.storage.storageSizeGB -o tsv) } else { 0 }
  }
  $vmRoles = @($resources | Where-Object { $_['type'] -eq 'Microsoft.Compute/virtualMachines' } |
      ForEach-Object { (ConvertTo-EaasTags $_['tags'])['EaasVm'] } | Where-Object { $_ -in 'win', 'sql', 'lnx' })
  $publicKey = ''
  if ('lnx' -in $vmRoles) {
    # G-9: an existing Linux VM keeps its key; a different key is never pushed.
    $keys = @($resources | Where-Object { $_['type'] -eq 'Microsoft.Compute/sshPublicKeys' })
    if ($keys.Count -gt 1) { $keys = @($keys | Where-Object { (ConvertTo-EaasTags $_['tags'])['ManagedBy'] -ceq 'EaaS' }) }
    if ($keys.Count -eq 1) { $publicKey = Invoke-EaasAz resource show --ids $keys[0]['id'] --query properties.publicKey -o tsv }
    if (-not $publicKey) { throw "[G-9] The Linux VM exists but its SSH public key resource is missing or ambiguous in $rgName; a different key is never pushed." }
  }
  # A break-glass secret deleted by hand while its VM exists is reported, never regenerated. The ARM read returns the
  # secret's metadata only, never its value. Only the app's own vault counts (a team may add vaults of its own).
  $vaultId = @($resources | Where-Object { $_['type'] -eq 'Microsoft.KeyVault/vaults' -and $_['name'] -eq "kv-$app-$tier-$instance" } |
      ForEach-Object { $_['id'] }) | Select-Object -First 1
  $secretNames = @{ win = 'vm-win-admin-password'; sql = 'vm-sql-admin-password'; lnx = 'vm-lnx-ssh-private-key' }
  foreach ($role in @($vmRoles | Where-Object { $vaultId })) {
    if (-not (Invoke-EaasAz resource show --ids "$vaultId/secrets/$($secretNames[$role])" --query id -o tsv)) {
      Add-RunWarning "Secret $($secretNames[$role]) is missing while its VM exists: reset the VM credential (az vm user update) and store a new secret version (docs/OPERATIONS.md)."
    }
  }

  # 6. Credentials only for VM roles that do not exist yet (write-once). Never printed; masked in GitHub.
  $winPassword = if ('win' -in $vmRoles) { '' } else { New-EaasPassword }
  $sqlPassword = if ('sql' -in $vmRoles) { '' } else { New-EaasPassword }
  Add-EaasMask $winPassword
  Add-EaasMask $sqlPassword
  $sshPrivateKey = ''
  if ('lnx' -notin $vmRoles) {
    $keyFile = Join-Path $work 'eaas-key'
    $tempFiles.AddRange([string[]]@($keyFile, "$keyFile.pub"))
    Remove-Item -LiteralPath $keyFile, "$keyFile.pub" -Force -ErrorAction Ignore
    $null = & ssh-keygen -q -t rsa -b 4096 -N '' -C "eaas-$app-$tier" -f $keyFile
    if ($LASTEXITCODE -ne 0) { throw 'ssh-keygen could not create the Linux VM key pair.' }
    $sshPrivateKey = [IO.File]::ReadAllText($keyFile)
    $publicKey = [IO.File]::ReadAllText("$keyFile.pub").Trim()
    Add-EaasMask $sshPrivateKey
  }
  $newRoles = @('win', 'sql', 'lnx' | Where-Object { $_ -notin $vmRoles })
  $facts['Credentials'] = if ($newRoles) { "new for the VMs that do not exist yet: $($newRoles -join ', ')" } else { 'none (every VM exists; nothing is re-sent)' }

  # 7. Compile once with the Bicep on PATH (the pinned version CI validated).
  $templateFile = Join-Path $work "eaas-$tier.json"
  $tempFiles.Add($templateFile)
  $buildLog = & bicep build (Join-Path $repo "environments/$tier.bicep") --outfile $templateFile 2>&1
  if ($LASTEXITCODE -ne 0) { $buildLog | ForEach-Object { Write-Host $_ }; throw "bicep build of environments/$tier.bicep failed." }

  # 8. Parameters file with exactly the parameters this tier declares (ARM rejects undeclared ones). Unset groups are ''.
  $values = [ordered]@{
    appName = $app; owner = $owner; costCenter = $costCenter; instanceId = $instance; addressPrefix = $prefix; location = $location
    dbAdmin = [ordered]@{ objectId = $dbAdminId; name = $dbAdminName; principalType = $dbAdminType }
    tierAdminGroupId = $tierAdmin; tierReaderGroupId = $tierReader; teamAdminGroupId = $teamAdmin; teamReaderGroupId = $teamReader
    allowedIpRanges = $ranges; alertEmail = $alertEmail; frontDoorOriginHost = $originHost; existing = $existing
    vmWinPassword = $winPassword; vmSqlPassword = $sqlPassword; vmLnxSshPrivateKey = $sshPrivateKey; vmLnxSshPublicKey = $publicKey
  }
  $declared = (Get-Content -LiteralPath $templateFile -Raw | ConvertFrom-Json -AsHashtable)['parameters']
  $parameters = [ordered]@{}
  foreach ($name in $declared.Keys) {
    if ($values.Contains($name)) { $parameters[$name] = @{ value = $values[$name] } }
    elseif (-not $declared[$name].Contains('defaultValue')) { throw "environments/$tier.bicep declares parameter '$name' without a default, and Deploy-App.ps1 has no value for it." }
  }
  $parameterFile = Join-Path $work 'eaas-params.json'
  $tempFiles.Add($parameterFile)
  $document = [ordered]@{ '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'; contentVersion = '1.0.0.0'; parameters = $parameters }
  Write-EaasSecretFile $parameterFile ($document | ConvertTo-Json -Depth 10)

  # 9. What-If with full payloads, so an existing resource shows as NoChange or Modify (with ResourceIdOnly every one is
  #    Deploy). The payloads stay in memory: only the change type and resource ID of each change are read and printed, and
  #    What-If does not evaluate references to secure parameters, so no secret is in them.
  Write-Host "What-If of $deployment ..."
  $deployArgs = @('--name', $deployment, '--location', $location, '--template-file', $templateFile, '--parameters', "@$parameterFile")
  $whatIf = Invoke-EaasAzJson deployment sub what-if @deployArgs --result-format FullResourcePayloads --no-pretty-print
  if ($whatIf['status'] -ne 'Succeeded') { throw "What-If $($whatIf['status']): $(Format-EaasError $whatIf['error'])" }
  $changes = @($whatIf['changes'] | Where-Object { $_ })
  $types = 'Create', 'Modify', 'Delete', 'Deploy', 'NoChange', 'Ignore', 'Unsupported'
  $count = @{}
  foreach ($type in $types) { $count[$type] = @($changes | Where-Object { $_['changeType'] -eq $type }).Count }
  $facts['What-If'] = ($types | ForEach-Object { "$_ $($count[$_])" }) -join ' | '
  Write-Host $facts['What-If']
  # What needs attention first: Delete and Unsupported, then Create, Modify and Deploy.
  $rank = @{ Delete = 0; Unsupported = 1; Create = 2; Modify = 3; Deploy = 4 }
  $listed = @($changes | Where-Object { $_['changeType'] -notin 'NoChange', 'Ignore' } | Sort-Object -Stable { $rank[[string]$_['changeType']] ?? 9 } |
      ForEach-Object { "$($_['changeType']) $($_['resourceId'])" })
  $sections.AddRange((Format-EaasDetails "What-If changes ($($listed.Count), first 100)" ($listed | Select-Object -First 100)))
  $ignored = @($changes | Where-Object { $_['changeType'] -eq 'Ignore' } | ForEach-Object { [string]$_['resourceId'] })
  $sections.AddRange((Format-EaasDetails "Ignore ($($ignored.Count)): not in the template (team resources, endpoint NICs) or not evaluated by What-If" $ignored))
  if ($count['Delete'] -or $count['Unsupported']) { Add-RunWarning "What-If reports Delete $($count['Delete']) and Unsupported $($count['Unsupported']): review the list before deploying." }
  # Where What-If cannot analyse part of the deployment, the Azure CLI (2.75 or later) returns diagnostics and the
  # changes that may happen there. A module whose resource names or conditions depend on another module's outputs is
  # skipped on every run (NestedDeploymentShortCircuited, level Warning), so only an Error-level diagnostic raises a run
  # warning.
  $whatIfDiagnostics = @($whatIf['diagnostics'] | Where-Object { $_ })
  $potential = @($whatIf['potentialChanges'] | Where-Object { $_ } | ForEach-Object { "$($_['changeType']) $($_['resourceId'])" })
  if ($whatIfDiagnostics.Count -or $potential.Count) {
    $facts['What-If'] += " | not analysed: $($whatIfDiagnostics.Count) diagnostic(s), $($potential.Count) potential change(s)"
    $sections.AddRange((Format-EaasDetails "What-If diagnostics ($($whatIfDiagnostics.Count)): these parts are not in the lists above" ($whatIfDiagnostics | ForEach-Object {
            $text = "$($_['level']) $($_['code']) $($_['target']): $($_['message'])"
            $text.Substring(0, [Math]::Min(500, $text.Length))
          })))
    $sections.AddRange((Format-EaasDetails "What-If potential changes ($($potential.Count), first 100)" ($potential | Select-Object -First 100)))
  }
  $diagnosticErrors = @($whatIfDiagnostics | Where-Object { $_['level'] -eq 'Error' })
  if ($diagnosticErrors.Count) { Add-RunWarning "What-If reports $($diagnosticErrors.Count) error diagnostic(s): review them in the job summary before deploying." }
  if ($tier -ne 'prod' -and -not $ranges.Count) {
    Add-RunWarning "ALLOWED_IP_RANGES is empty: $tier endpoints admit only the app's subnets and NAT IP$(if ($tier -eq 'uat') { '; Front Door blocks every client' })."
  }
  # ALLOWED_IP_RANGES entries the list no longer has. Azure SQL and PostgreSQL keep their firewall rules (child resources
  # that an incremental deployment never deletes), so a deploy removes them afterwards. The Logic App access control and
  # nsg-appgw are written only when they are created, so they keep the ranges they were created with.
  $firewallCommands = @{ 'Microsoft.Sql/servers' = 'sql', 'server'; 'Microsoft.DBforPostgreSQL/flexibleServers' = 'postgres', 'flexible-server' }
  $servers = @($resources | Where-Object { $tier -ne 'prod' -and $firewallCommands.Contains([string]$_['type']) -and $_['name'] -in "sql-$app-$tier-$instance", "psql-$app-$tier-$instance" })
  $staleRules = @(foreach ($server in $servers) {
      $command = $firewallCommands[[string]$server['type']]
      try { $ruleNames = [string[]]@(Invoke-EaasAzJson @command firewall-rule list -g $rgName -s $server['name'] --query '[].name') }
      catch { Add-RunWarning "Could not list the firewall rules of $($server['name']): $($_.Exception.Message)"; continue }
      foreach ($rule in (Select-EaasStaleFirewallRule $ruleNames $ranges.Count)) { [pscustomobject]@{ Command = $command; Server = [string]$server['name']; Rule = $rule } }
    })
  $sections.AddRange((Format-EaasDetails "Firewall rules of removed ALLOWED_IP_RANGES entries ($($staleRules.Count)), removed after a deploy" ($staleRules | ForEach-Object { "$($_.Server) $($_.Rule)" })))
  $previousRanges = [string[]]@($lastValues['allowedIpRanges'] | Where-Object { $_ })
  if ($recorded -and $tier -ne 'prod' -and $lastValues.Contains('allowedIpRanges') -and
    (($previousRanges | Sort-Object -Unique) -join ',') -cne (($ranges | Sort-Object -Unique) -join ',')) {
    $createOnce = @(if ($existing['logicApp']) { 'the Logic App access control' }; if ($existing['appGwNsg'] -and $tier -in 'dev', 'qa') { "nsg-appgw-$app-$tier" })
    if ($createOnce.Count) { Add-RunWarning "ALLOWED_IP_RANGES changed since the last deploy, but $($createOnce -join ' and ') keep the ranges they were created with: change them by hand (docs/OPERATIONS.md)." }
  }
  $roles = Get-Content -LiteralPath (Join-Path $repo 'modules/roles.json') -Raw | ConvertFrom-Json -AsHashtable
  if ($action -eq 'what-if') {
    if ($rg) {
      # Preview of the access reconcile: pipeline-owned group grants whose (group, role) pair the request no longer has.
      # With no group set, every such grant is listed.
      $kinds = @{ admin = $adminGroups; reader = $readerGroups }
      $wanted = [string[]]@(foreach ($kind in $kinds.Keys) { foreach ($group in $kinds[$kind]) { $roles['groupKinds'][$kind] | ForEach-Object { "$group/$($roles['roles'][$_])" } } })
      $stale = @(Select-EaasStaleAssignment -Assignments (Get-EaasRoleAssignment $rgId) -Scope $rgId -Keep $wanted)
      $facts['Access'] += " | a deploy would remove: $($stale.Count)"
      $sections.AddRange((Format-EaasDetails 'Access a deploy would remove (group, role)' ($stale | ForEach-Object { "$($_['properties']['principalId']) $($_['properties']['roleDefinitionId'])" })))
    }
    if ($staleRules.Count) { $facts['Network'] += " | old firewall rules a deploy would remove: $($staleRules.Count)" }
    $status = 'WHAT-IF ONLY'
    exit 0
  }

  # 10. dev/qa/uat: start deallocated EaaS VMs so extension updates succeed; the finally block deallocates them again.
  if ($recorded -and $tier -ne 'prod') {
    $startedVms = @(Invoke-EaasAzJson vm list -g $rgName -d --query "[?tags.EaasVm && (powerState=='VM deallocated' || powerState=='VM stopped')].id")
    if ($startedVms.Count) { Write-Host "Starting $($startedVms.Count) VM(s) for the deployment ..."; $null = Invoke-EaasAz vm start --ids @startedVms }
  }
  $facts['Checks'] += " | VMs started: $(if ($startedVms.Count) { ($startedVms | ForEach-Object { ($_ -split '/')[-1] }) -join ', ' } else { 'none' })"

  # 11. Deploy without waiting, then poll every 60 s with an OIDC re-login every 20 minutes (a first uat or prod deploy
  #     can outlive the first access token).
  if (((Get-Date) - $lastLogin).TotalMinutes -ge 20) { Update-EaasAzLogin; $lastLogin = Get-Date }
  $null = Invoke-EaasAz deployment sub create @deployArgs --no-wait
  Write-Host "Deployment $deployment submitted; polling every 60 s."
  $deployStart = Get-Date
  $state = 'Accepted'
  $readFailures = 0
  while ($state -notin 'Succeeded', 'Failed', 'Canceled') {
    if (((Get-Date) - $started).TotalMinutes -ge 225) { throw "Deployment $deployment is still $state in Azure after 225 minutes: rerun after it finishes." }
    Start-Sleep -Seconds 60
    if (((Get-Date) - $lastLogin).TotalMinutes -ge 20) {
      try { Update-EaasAzLogin; $lastLogin = Get-Date } catch { Write-EaasLog warning "Re-login failed ($($_.Exception.Message)); retrying at the next poll." }
    }
    try { $state = Invoke-EaasAz deployment sub show --name $deployment --query properties.provisioningState -o tsv; $readFailures = 0 }
    catch { $readFailures++; if ($readFailures -ge 5) { throw }; Write-Host "Could not read the deployment ($readFailures/5): $($_.Exception.Message)" }
    Write-Host ('[{0:HH:mm}] {1} ({2:N0} min)' -f (Get-Date).ToUniversalTime(), $state, ((Get-Date) - $deployStart).TotalMinutes)
  }
  $facts['Deploy'] = "$deployment | $([int]((Get-Date) - $deployStart).TotalMinutes) min | $state"

  # 12. Failure: failed operations at subscription scope and one level into the resource group, with hints.
  if ($state -ne 'Succeeded') {
    $failed = @(Get-FailedOperation deployment operation sub list --name $deployment)
    foreach ($nested in @($failed)) {
      if ($nested.Id -match '/resourceGroups/([^/]+)/providers/Microsoft\.Resources/deployments/([^/]+)$') {
        $failed += @(Get-FailedOperation deployment operation group list -g $Matches[1] --name $Matches[2])
      }
    }
    $diagnostics = ($failed | ForEach-Object Text) -join ' '
    $lines = @($failed | ForEach-Object { $_.Text.Substring(0, [Math]::Min(500, $_.Text.Length)) })
    $lines | ForEach-Object { Write-Host "  $_" }
    $sections.AddRange((Format-EaasDetails "Failed operations ($($lines.Count))" $lines))
    throw "Deployment $deployment finished $state; the failed operations are listed in the job summary."
  }

  # 13. Success: outputs, naming drift (G-10), access reconcile, prod Private Link approvals.
  $rawOutputs = Invoke-EaasAzJson deployment sub show --name $deployment --query properties.outputs
  $out = @{}
  foreach ($key in @(if ($rawOutputs) { $rawOutputs.Keys })) { $out[$key] = $rawOutputs[$key]['value'] }
  $nsgNames = $out['nsgNames'] ?? @{}
  if ($nsgNames['appGw'] -cne "nsg-appgw-$app-$tier" -or $nsgNames['dbw'] -cne "nsg-dbw-$app-$tier") {
    throw "[G-10] The template's NSG names differ from nsg-appgw-$app-$tier and nsg-dbw-$app-$tier, which this script probes: fix the drift."
  }
  # The desired grants are the template output groupAssignmentNames: empty when no group is set, and then every
  # pipeline-owned group grant goes. A missing output, or a count that does not fit the requested groups, means the
  # template and this script disagree; nothing is removed then.
  if (-not $out.Contains('groupAssignmentNames')) { throw '[G-10] The template has no output groupAssignmentNames: the access reconcile is refused.' }
  $keep = [string[]]@($out['groupAssignmentNames'] | Where-Object { $_ })
  $grantCount = Get-EaasGrantCount $roles $adminGroups $readerGroups
  if ($keep.Count -ne $grantCount) {
    throw "[G-10] The template made $($keep.Count) group role assignments, not the $grantCount that the requested groups need: the access reconcile is refused."
  }
  $stale = @(Select-EaasStaleAssignment -Assignments (Get-EaasRoleAssignment $rgId) -Scope $rgId -Keep $keep)
  # A removal the deploy identity's condition refuses (a role taken out of roles.json without retiring it) leaves the
  # deployment as it is: it becomes a warning with the command to run by hand, and the other removals go on.
  $removed = [System.Collections.Generic.List[object]]::new()
  foreach ($assignment in $stale) {
    try { $null = Invoke-EaasAz role assignment delete --ids $assignment['id']; $removed.Add($assignment) }
    catch {
      Add-RunWarning ("Could not remove the role assignment of group $($assignment['properties']['principalId']) (role " +
        "$(([string]$assignment['properties']['roleDefinitionId'] -split '/')[-1])): delete it by hand with az role assignment delete --ids $($assignment['id']). " +
        "$(Get-EaasErrorHint $_.Exception.Message) $($_.Exception.Message)")
    }
  }
  $facts['Access'] += " | removed: $($removed.Count)$(if ($removed.Count -lt $stale.Count) { ", not removed: $($stale.Count - $removed.Count)" })"
  $sections.AddRange((Format-EaasDetails 'Access removed (group, role)' ($removed | ForEach-Object { "$($_['properties']['principalId']) $($_['properties']['roleDefinitionId'])" })))
  # A team or tier admin group that is no longer an admin group also loses its Cosmos DB data-plane grant.
  $adminRoleIds = [string[]]@($roles['groupKinds']['admin'] | ForEach-Object { $roles['roles'][$_] })
  $dropped = Get-EaasDroppedAdminGroup -Removed $stale -AdminRoleIds $adminRoleIds -Previous $recordedTeamAdmin -AdminGroups $adminGroups
  if ($dropped.Count) {
    $cosmosRemoved = 0
    foreach ($account in @(Invoke-EaasAzJson resource list -g $rgName --resource-type Microsoft.DocumentDB/databaseAccounts --query '[].name')) {
      foreach ($grant in @(Invoke-EaasAzJson cosmosdb sql role assignment list -a $account -g $rgName | Where-Object { (Get-EaasField $_ 'principalId') -in $dropped })) {
        $null = Invoke-EaasAz cosmosdb sql role assignment delete -a $account -g $rgName -i $grant['name'] --yes
        $cosmosRemoved++
      }
    }
    $facts['Access'] += " | Cosmos DB grants of previous admin groups removed: $cosmosRemoved"
  }
  if ($tier -eq 'prod') {
    $expected = @($out['frontDoorPrivateLinkTargetIds'] | Where-Object { $_ } | ForEach-Object {
        [pscustomobject]@{ Target = $_; Key = "eaas-afd-$app-prod"; ByMessage = $true; Label = "Front Door -> $(($_ -split '/')[-1])" } })
    $expected += @($out['dataFactoryManagedPrivateEndpointNames'] | Where-Object { $_ } | ForEach-Object {
        [pscustomobject]@{ Target = $out['dataLakeId']; Key = "$($out['dataFactoryName']).$_"; ByMessage = $false; Label = "Data Factory $_ -> Data Lake" } })
    $approvals = @(Approve-PrivateLink $expected)
    $facts['Approvals'] = $approvals -join ' | '
    $approvals | Where-Object { $_ -notmatch 'approved$' } | ForEach-Object { Add-RunWarning "Private Link: $_" }
  }
  $facts['Network'] += " | NAT IP $($out['natPublicIp'])"
  # Firewall rules of ALLOWED_IP_RANGES entries the list no longer has (found before the deployment); a failure is a warning.
  $rulesRemoved = 0
  foreach ($item in $staleRules) {
    $command = $item.Command
    $confirm = @(if ($command[0] -eq 'postgres') { '--yes' })
    try { $null = Invoke-EaasAz @command firewall-rule delete -g $rgName -s $item.Server -n $item.Rule @confirm; $rulesRemoved++ }
    catch { Add-RunWarning "Could not remove the firewall rule $($item.Rule) of $($item.Server): delete it by hand (docs/OPERATIONS.md). $($_.Exception.Message)" }
  }
  if ($staleRules.Count) { $facts['Network'] += " | old firewall rules removed: $rulesRemoved of $($staleRules.Count)" }
  # Only the groups Azure creates for the app: another group whose name starts the same (rg-<tier>-eaas-platform) is not.
  $facts['Outside'] = @(Invoke-EaasAzJson group list --query "[?starts_with(name, '$rgName-')].name" | Where-Object { Test-EaasAzureGroup $_ $rgName }) -join ', '
  $rows = foreach ($key in @($out.Keys | Sort-Object)) {
    $text = if ($out[$key] -is [System.Collections.IDictionary]) { $out[$key] | ConvertTo-Json -Compress } else { @($out[$key]) -join ', ' }
    "| $key | $($text -replace '\|', '\|') |"
  }
  $sections.AddRange([string[]](@('| Output | Value |', '|---|---|') + $rows + ''))
  $status = 'DEPLOYED'
  exit 0
}
catch {
  $message = $_.Exception.Message
  $status = if ($message -match '^\[(G-\d+)\]') { "REFUSED: $($Matches[1])" } else { 'FAILED' }
  Write-EaasLog error $message
  $facts['Error'] = $message.Substring(0, [Math]::Min(1500, $message.Length))
  $facts['Hints'] = (Get-EaasErrorHint "$message $diagnostics") -join ' / '
  exit 1
}
finally {
  foreach ($file in $tempFiles) { Remove-Item -LiteralPath $file -Force -ErrorAction Ignore }
  if ($startedVms.Count) {
    try { $null = Invoke-EaasAz vm deallocate --ids @startedVms --no-wait; Write-Host "Deallocating the $($startedVms.Count) VM(s) this run started." }
    catch { Write-EaasLog warning "Could not deallocate the VMs this run started: $($_.Exception.Message)" }
  }
  $facts['Warnings'] = $warnings -join ' / '
  if ($status -ne 'VALID') {
    try { Write-EaasSummary "deploy_${tier}: $app - $status" $facts $sections } catch { Write-EaasLog warning "Could not write the job summary: $($_.Exception.Message)" }
  }
}
