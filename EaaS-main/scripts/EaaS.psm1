# Shared helpers of scripts/Deploy-App.ps1 and scripts/Remove-App.ps1 (deploy and clean-up of one rg-<env>-<app>).
# Input checks, the fail-closed Azure CLI wrapper, OIDC re-login, address picker, credentials, reconcile diff, job summary.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# Input rules: case-sensitive pattern and the text shown when a value breaks it.
$guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$Rules = @{
  Tier        = '^(dev|qa|uat|prod)$', 'dev, qa, uat or prod'
  Action      = '^(what-if|deploy)$', 'what-if or deploy'
  Mode        = '^(plan|destroy)$', 'plan or destroy'
  App         = '^[a-z][a-z0-9]{1,9}$', '2-10 lower-case letters or digits starting with a letter, without azure, microsoft, windows, xbox, office or login, and not eaas'
  Owner       = '^[a-z][a-z0-9-]{1,38}[a-z0-9]$', 'a team slug of 3-40 characters (a-z, 0-9, -), never a person or an e-mail address'
  CostCenter  = '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$', '1-32 characters (letters, digits, . _ -)'
  Group       = "^(|none|$guid)$", 'empty (keep), none (remove) or an Entra group object ID, not all zeros'
  Prefix      = '^(|10\.(1[6-9]|[2-7][0-9])\.(0|16|32|48|64|80|96|112|128|144|160|176|192|208|224|240)\.0/20)$', 'empty (automatic) or a /20 of the tier pool, for example 10.16.32.0/20'
  Host        = '^(|none|(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63})$', 'empty (keep), none (default origins) or a lower-case host name'
  Guid        = "^$guid$", 'a GUID, not all zeros'
  Location    = '^[a-z][a-z0-9]{2,30}$', 'an Azure region name such as eastus'
  DbAdminName = "^[A-Za-z0-9][A-Za-z0-9 ._@'-]{0,127}$", "the group's display name or the user's principal name (1-128 letters, digits, space . _ @ ' -)"
  DbAdminType = '^(Group|User)$', 'Group or User'
  Email       = '^[^@\s,]+@[^@\s,]+\.[A-Za-z]{2,}$', 'one e-mail address'
}
$TierPools = @{ dev = '10.16.0.0/12'; qa = '10.32.0.0/12'; uat = '10.48.0.0/12'; prod = '10.64.0.0/12' }

function Test-EaasValue {
  # True when $Value satisfies rule $Kind. GUIDs must already be lower-case.
  param([string]$Kind, [AllowEmptyString()][string]$Value)
  # A line break never passes: '$' in a .NET pattern also matches before a final newline.
  if ($Value -match '[\r\n]' -or $Value -cnotmatch $Rules[$Kind][0]) { return $false }
  # 'eaas' is reserved: the platform names rg-<tier>-eaas-platform and id-eaas-deploy-<tier> use it.
  if ($Kind -eq 'App' -and ($Value -match 'azure|microsoft|windows|xbox|office|login' -or $Value -ceq 'eaas')) { return $false }
  return $Value -ne '00000000-0000-0000-0000-000000000000'
}

function Get-EaasInput {
  # An environment variable, trimmed; '' when it is not set. -Lower lower-cases it (GUIDs).
  param([string]$Name, [switch]$Lower)
  $value = ([Environment]::GetEnvironmentVariable($Name) ?? '').Trim()
  if ($Lower) { return $value.ToLowerInvariant() }
  return $value
}

function Assert-EaasInput {
  # The validated value of environment variable $Name; stops the run (guard G-1) when it is missing or breaks rule $Kind.
  param([string]$Name, [string]$Kind, [switch]$Required, [switch]$Lower)
  $value = Get-EaasInput $Name -Lower:$Lower
  if (-not $value -and $Required) { throw "[G-1] $Name is missing: $($Rules[$Kind][1])." }
  if ($value -and -not (Test-EaasValue $Kind $value)) { throw "[G-1] $Name is not valid: $($Rules[$Kind][1])." }
  return $value
}

function Assert-EaasGroups {
  # The access groups after the sticky values are resolved; '' means not set. Every set group appears once: the tier
  # groups differ from each other, and the team groups are GUIDs that differ from each other and from the set tier groups.
  param([string]$TierAdmin, [string]$TierReader, [string]$TeamAdmin, [string]$TeamReader)
  if ($TierAdmin -and $TierAdmin -eq $TierReader) { throw '[G-1] PIM_ADMIN_GROUP_ID and PIM_READER_GROUP_ID must differ.' }
  $tierGroups = @(@($TierAdmin, $TierReader) | Where-Object { $_ })
  foreach ($group in @($TeamAdmin, $TeamReader) | Where-Object { $_ }) {
    if (-not (Test-EaasValue Guid $group) -or $group -in $tierGroups) {
      throw '[G-1] A team group (input or recorded tag) must be a group object ID that differs from PIM_ADMIN_GROUP_ID and PIM_READER_GROUP_ID.'
    }
  }
  if ($TeamAdmin -and $TeamAdmin -eq $TeamReader) { throw '[G-1] The team admin group and the team reader group must differ.' }
}

function Test-EaasTierTag {
  # Guard G-3: true when the subscription tag EaasTier lists $Tier. The tag holds one tier, or a comma-separated list
  # without spaces when a sandbox subscription hosts several tiers (for example dev,uat,prod). Elements match exactly.
  param([AllowEmptyString()][string]$Tag, [string]$Tier)
  return [bool]$Tier -and $Tier -cin ($Tag -split ',')
}

function Resolve-EaasSticky {
  # Sticky optional input: empty keeps the recorded value, 'none' clears it, anything else replaces it.
  param([AllowEmptyString()][string]$Value, [AllowEmptyString()][string]$Recorded)
  if ($Value -eq '') { return $Recorded }
  if ($Value -eq 'none') { return '' }
  return $Value
}

function Resolve-EaasRecordedSticky {
  # A sticky input of an app against its request record. $Recorded is the value in the parameters of the app's last
  # subscription deployment eaas-<tier>-<app>, which groups with rights on the resource group cannot write; $Tag is the
  # resource group tag that mirrors it, which an admin group (Contributor) can edit. An empty input keeps the recorded
  # value only while the tag still equals it; otherwise the run stops (guard G-5) until the input is set explicitly.
  param([AllowEmptyString()][string]$Value, [AllowEmptyString()][string]$Recorded, [AllowEmptyString()][string]$Tag,
    [string]$TagName, [string]$Group)
  if ($Value -eq '' -and $Tag -cne $Recorded) {
    throw ("[G-5] The tag $TagName of $Group is '$Tag', but the last deployment recorded '$Recorded': the tag was changed " +
      'outside the pipeline (or that deployment failed before it wrote the tags). Rerun with the input set explicitly ' +
      '(the intended value, or none).')
  }
  return Resolve-EaasSticky $Value $Recorded
}

function Test-EaasStaleRecord {
  # True when a new app (no EaasState: $Recorded false) finds its subscription deployment eaas-<tier>-<app> finished
  # in a location other than $Location, left by an earlier app of the same name before AZURE_LOCATION changed. ARM
  # refuses to reuse a deployment name in another location, What-If included, and a new app never reads that record,
  # so the run deletes it. An existing app's record is never stale. $Record: its state and location, or nothing.
  param([bool]$Recorded, $Record, [string]$Location)
  if ($Recorded -or -not $Location -or $Record -isnot [System.Collections.IDictionary]) { return $false }
  # Compared without spaces or case: Azure may write a region as its display name (West US 3 for westus3).
  $old = [string]$Record['location'] -replace '\s'
  return $old -and $old -ne ($Location -replace '\s') -and $Record['state'] -in 'Succeeded', 'Failed', 'Canceled'
}

# Address plan: one /20 per app from the tier's /12 pool. Addresses are 32-bit numbers in [long].
function ConvertTo-EaasRange {
  # 'a.b.c.d/n' or a bare IPv4 address as its first and last address; $null for anything else (IPv6, names).
  param([string]$Cidr)
  if ($Cidr -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(/(\d{1,2}))?$') { return $null }
  $m = $Matches
  $octets = @([long]$m[1], [long]$m[2], [long]$m[3], [long]$m[4])
  $bits = if ($m[6]) { [int]$m[6] } else { 32 }
  if (@($octets | Where-Object { $_ -gt 255 }).Count -or $bits -gt 32) { return $null }
  $address = ($octets[0] -shl 24) + ($octets[1] -shl 16) + ($octets[2] -shl 8) + $octets[3]
  $size = [long]1 -shl (32 - $bits)
  $first = $address - ($address % $size)
  return [pscustomobject]@{ First = $first; Last = $first + $size - 1; Bits = $bits; HostBitsSet = $address -ne $first }
}

function Test-EaasOverlap {
  # True when two ranges of ConvertTo-EaasRange share an address.
  param($A, $B)
  return $A.First -le $B.Last -and $B.First -le $A.Last
}

function Get-EaasTierPool {
  # The /12 address pool of a tier.
  param([string]$Tier)
  return $TierPools[$Tier]
}

function Test-EaasPrefixInPool {
  # True when $Prefix lies inside the tier's pool.
  param([string]$Tier, [string]$Prefix)
  $pool = ConvertTo-EaasRange $TierPools[$Tier]
  $range = ConvertTo-EaasRange $Prefix
  return $null -ne $range -and $range.First -ge $pool.First -and $range.Last -le $pool.Last
}

function Get-EaasOverlap {
  # The entries of $UsedPrefixes that share addresses with $Prefix (guard G-8).
  param([string]$Prefix, [string[]]$UsedPrefixes = @())
  $range = ConvertTo-EaasRange $Prefix
  return , [string[]]@($UsedPrefixes | Where-Object { ($used = ConvertTo-EaasRange $_) -and (Test-EaasOverlap $range $used) })
}

function Get-EaasFreePrefix {
  # The first /20 of the tier pool that overlaps none of $UsedPrefixes (IPv6 and other non-IPv4 entries are ignored).
  param([string]$Tier, [string[]]$UsedPrefixes = @())
  $pool = ConvertTo-EaasRange $TierPools[$Tier]
  $used = @($UsedPrefixes | ForEach-Object { ConvertTo-EaasRange $_ } | Where-Object { $_ })
  for ($first = $pool.First; $first -lt $pool.Last; $first += 4096) {
    $slot = [pscustomobject]@{ First = $first; Last = $first + 4095 }
    if (-not @($used | Where-Object { Test-EaasOverlap $slot $_ }).Count) {
      return '{0}.{1}.{2}.{3}/20' -f ($first -shr 24), (($first -shr 16) -band 255), (($first -shr 8) -band 255), ($first -band 255)
    }
  }
  throw "[G-8] The $Tier address pool $($TierPools[$Tier]) has no free /20 left."
}

function ConvertTo-EaasAllowedRanges {
  # ALLOWED_IP_RANGES as a list. Refuses more than 20 entries, malformed or non-network entries, /31, prefixes
  # shorter than /16 and private or reserved ranges, which the service firewalls reject. Empty = closed.
  param([AllowEmptyString()][string]$Value)
  $blocked = '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '0.0.0.0/8' |
    ForEach-Object { ConvertTo-EaasRange $_ }
  $entries = [string[]]@($Value -split ',' | ForEach-Object Trim | Where-Object { $_ })
  if ($entries.Count -gt 20) { throw "[G-1] ALLOWED_IP_RANGES has $($entries.Count) entries; at most 20 are allowed." }
  foreach ($entry in $entries) {
    $range = ConvertTo-EaasRange $entry
    if ($entry -notmatch '^(\d{1,3}\.){3}\d{1,3}(/(1[6-9]|2\d|3[0-2]))?$' -or -not $range -or $range.Bits -eq 31 -or $range.HostBitsSet) {
      throw "[G-1] ALLOWED_IP_RANGES entry '$entry' must be a public IPv4 address or a network prefix from /16 to /32 (not /31)."
    }
    if (@($blocked | Where-Object { Test-EaasOverlap $range $_ }).Count) { throw "[G-1] ALLOWED_IP_RANGES entry '$entry' is a private or reserved range." }
  }
  return , $entries
}

# Credentials and instance ID. Values stay in memory; GitHub masks them in every log line.
function New-EaasInstanceId {
  # 4 random lower-case hex characters for global and data-keeping names; redrawn after a clean-up, so a re-created app
  # never meets the soft-deleted vault, OpenAI account or workspace of the previous one.
  return [Security.Cryptography.RandomNumberGenerator]::GetHexString(4, $true)
}

function New-EaasPassword {
  # 32 random characters that start with a letter and contain an upper-case letter, a lower-case letter, a digit and
  # one of !#*+-.:=?_~ (symbols that no shell, YAML file or Azure CLI argument treats specially).
  $letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz'
  $all = $letters + '0123456789!#*+-.:=?_~'
  do {
    $chars = @($letters[[Security.Cryptography.RandomNumberGenerator]::GetInt32($letters.Length)])
    $chars += 1..31 | ForEach-Object { $all[[Security.Cryptography.RandomNumberGenerator]::GetInt32($all.Length)] }
    $password = -join $chars
  } until ($password -cmatch '[A-Z]' -and $password -cmatch '[a-z]' -and $password -match '\d' -and $password -match '[!#*+\-.:=?_~]')
  return $password
}

function Add-EaasMask {
  # Asks GitHub Actions to hide a secret (each line of it) in all later log output. Prints nothing outside GitHub Actions.
  param([AllowEmptyString()][string]$Value)
  if ($env:GITHUB_ACTIONS -ne 'true') { return }
  foreach ($line in ($Value -split "`r?`n") | Where-Object { $_.Trim() }) { Write-Host "::add-mask::$($line.Trim())" }
}

function Write-EaasSecretFile {
  # Writes text to a new file that only the current user can read (mode 600 on Linux). The caller deletes it.
  param([string]$Path, [string]$Text)
  Remove-Item -LiteralPath $Path -Force -ErrorAction Ignore
  $null = New-Item -ItemType File -Path $Path
  if (-not $IsWindows) { [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]'UserRead, UserWrite') }
  [IO.File]::WriteAllText($Path, $Text)
}

# Azure CLI (guard G-4) and the OIDC re-login for long runs.
function Invoke-EaasAz {
  # Runs az and returns its output text. Fails closed: returns nothing only for exit code 3 (the resource does not
  # exist); any other failure stops the run. Never prints its arguments (they can hold a token): errors name the command.
  $errorFile = [IO.Path]::GetTempFileName()
  try {
    $output = & az @args --only-show-errors 2> $errorFile
    $code = $LASTEXITCODE
    $message = (Get-Content -LiteralPath $errorFile -Raw) ?? ''
  }
  finally { Remove-Item -LiteralPath $errorFile -Force -ErrorAction Ignore }
  if ($code -eq 3) { return }
  if ($code -ne 0) {
    $words = foreach ($word in $args) { if ($word -like '-*') { break }; $word }
    throw "az $($words -join ' ') failed (exit $code): $(($message -replace '\s+', ' ').Trim())"
  }
  return (@($output) -join "`n")
}

function Invoke-EaasAzJson {
  # Invoke-EaasAz with JSON output, parsed into hashtables; nothing when the resource does not exist.
  $text = Invoke-EaasAz @args -o json
  if ($text) { $text | ConvertFrom-Json -AsHashtable }
}

function Update-EaasAzLogin {
  # Signs the Azure CLI in again with a fresh GitHub OIDC token, so a deployment can outlive the first access token.
  # Needs the job permission id-token: write. The token is masked and never printed.
  $url = Get-EaasInput ACTIONS_ID_TOKEN_REQUEST_URL
  if (-not $url) { throw 'The Azure CLI login cannot be refreshed: no GitHub OIDC token endpoint (job permission id-token: write).' }
  $separator = if ($url.Contains('?')) { '&' } else { '?' }
  $uri = $url + $separator + 'audience=' + [uri]::EscapeDataString('api://AzureADTokenExchange')
  $token = (Invoke-RestMethod -Uri $uri -TimeoutSec 60 -Headers @{ Authorization = "Bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" }).value
  Add-EaasMask $token
  $null = Invoke-EaasAz login --service-principal -u $env:AZURE_CLIENT_ID -t $env:AZURE_TENANT_ID --federated-token $token --allow-no-subscriptions -o none
  $null = Invoke-EaasAz account set --subscription $env:AZURE_SUBSCRIPTION_ID
  Write-Host ('[{0:HH:mm}] Azure CLI login refreshed.' -f (Get-Date).ToUniversalTime())
}

function Get-EaasField {
  # A field of an Azure CLI object, whether or not the CLI flattened 'properties'.
  param($Object, [string]$Name)
  if ($Object -isnot [System.Collections.IDictionary]) { return $null }
  if ($Object.Contains($Name)) { return $Object[$Name] }
  if ($Object['properties'] -is [System.Collections.IDictionary]) { return $Object['properties'][$Name] }
  return $null
}

function ConvertTo-EaasTags {
  # The tags of an Azure object as a case-insensitive table of strings (empty when there are none).
  param($Tags)
  $table = @{}
  if ($Tags -is [System.Collections.IDictionary]) { foreach ($key in $Tags.Keys) { $table[$key] = [string]$Tags[$key] } }
  return $table
}

function ConvertTo-EaasDate {
  # A UTC date from JSON or a tag (DateTime or ISO text); $null when empty or unreadable.
  param($Value)
  if ($Value -is [datetime]) { return $Value.ToUniversalTime().Date }
  $date = [datetime]::MinValue
  $styles = [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
  if ([datetime]::TryParse([string]$Value, [cultureinfo]::InvariantCulture, $styles, [ref]$date)) { return $date.Date }
  return $null
}

# Access reconcile: the pipeline owns the group assignments with description 'eaas-managed' at the RG. Incremental
# deployments never delete, so a group or role that a later request drops is removed here.
function Get-EaasRoleAssignment {
  # Role assignments at (and inherited by) $Scope from the ARM REST API, whose shape always includes 'description'.
  param([string]$Scope)
  $response = Invoke-EaasAzJson rest --method get --url ($Scope + '/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&$filter=atScope()')
  return , @(if ($response) { $response['value'] })
}

function Select-EaasStaleAssignment {
  # Pipeline-owned group assignments at exactly $Scope that $Keep does not list. $Keep holds assignment names (from the
  # template output groupAssignmentNames) or 'principalId/roleId' pairs (What-If preview); empty $Keep selects all.
  param([object[]]$Assignments = @(), [string]$Scope, [string[]]$Keep = @())
  foreach ($assignment in $Assignments) {
    $p = $assignment['properties']
    if ($p['scope'] -ne $Scope -or $p['principalType'] -ne 'Group' -or $p['description'] -ne 'eaas-managed') { continue }
    $roleId = ([string]$p['roleDefinitionId'] -split '/')[-1]
    if ($Keep -notcontains $assignment['name'] -and $Keep -notcontains "$($p['principalId'])/$roleId") { $assignment }
  }
}

function Get-EaasGrantCount {
  # How many group assignments modules/access.bicep makes: every role of the admin kind in roles.json for each admin
  # group and every role of the reader kind for each reader group. Unset ('') groups count for nothing.
  param($Roles, [string[]]$AdminGroups = @(), [string[]]$ReaderGroups = @())
  $admins = @($AdminGroups | Where-Object { $_ }).Count
  $readers = @($ReaderGroups | Where-Object { $_ }).Count
  return $admins * @($Roles['groupKinds']['admin']).Count + $readers * @($Roles['groupKinds']['reader']).Count
}

function Get-EaasDroppedAdminGroup {
  # Groups that stop being admin groups: the principals of removed admin-role assignments and the previous team admin
  # group (RG tag), minus the groups that stay admins. Their Cosmos DB data-plane grants, which are not Azure RBAC, go too.
  param([object[]]$Removed = @(), [string[]]$AdminRoleIds = @(), [string[]]$Previous = @(), [string[]]$AdminGroups = @())
  $principals = @($Removed | Where-Object { ([string]$_['properties']['roleDefinitionId'] -split '/')[-1] -in $AdminRoleIds } |
      ForEach-Object { [string]$_['properties']['principalId'] })
  return , [string[]]@(@($Previous) + $principals | Where-Object { $_ -and $_ -notin $AdminGroups } | Sort-Object -Unique)
}

# What else belongs to an app: the resource groups Azure creates for it, and firewall rules a smaller list leaves behind.
function Test-EaasAzureGroup {
  # True when resource group $Name is one that Azure creates for the app group $AppGroup (names fixed in
  # environments/naming.bicep): <AppGroup>-aks-nodes, -cae-infra, -dbw-managed or -rp-<n>. A group that only starts
  # with the app group's name, such as rg-dev-eaas-platform or a group made by hand, is not.
  param([AllowEmptyString()][string]$Name, [string]$AppGroup)
  return $Name -match ('^' + [regex]::Escape($AppGroup) + '-(aks-nodes|cae-infra|dbw-managed|rp-\d+)$')
}

function Select-EaasStaleFirewallRule {
  # The Azure SQL or PostgreSQL firewall rules of ALLOWED_IP_RANGES that the list no longer has. The templates name one
  # rule per entry by position (allowed-ip-range-<n>), so with $Count entries every such rule with n >= $Count is stale.
  # Other rules (nat-gateway-egress, rules added by hand) are never selected.
  param([string[]]$Names = @(), [int]$Count)
  return , [string[]]@($Names | Where-Object { $_ -cmatch '^allowed-ip-range-(\d+)$' -and [int]$Matches[1] -ge $Count })
}

# Reporting: failure text, error hints, annotations and the job summary.
$Hints = [ordered]@{
  'PrincipalNotFound'                                            = 'A new identity has not replicated yet: rerun.'
  'AuthorizationFailed.*roleAssignments/write'                   = "A role or principal type is not allowed by the deploy identity's condition: check modules/roles.json, then rerun setup."
  'AuthorizationFailed.*roleAssignments/delete'                  = "The deploy identity's condition does not let it remove an assignment of that role: delete it by hand. To drop a group role, move it to retiredGroupRoles in modules/roles.json and rerun setup before the next deploy."
  'RoleAssignmentExists'                                         = 'An assignment with another name exists for the same principal, role and scope (made by hand): delete it, rerun.'
  'QuotaExceeded|SkuNotAvailable|OperationNotAllowed.*quota'     = 'Request quota (README quota table) or choose another size or region.'
  'NameNotAvailable|StorageAccountAlreadyTaken|VaultAlreadyExists' = 'A global name is taken: delete the failed first-run resource group and rerun (new instance ID).'
  'ReservedResourceName'                                         = 'The app name contains a reserved word: choose another.'
  'PropertyChangeNotAllowed'                                     = 'A create-time setting changed (node RG, retention, HNS, zones): revert it, or remove the app with deploy_cleanup_env and redeploy.'
  'OperationNotAllowed.*(not running|deallocated)'               = 'A VM was deallocated during the run (19:00 UTC shutdown): rerun.'
  'InvalidDeploymentLocation'                                    = 'AZURE_LOCATION changed after the app was created: keep the original region.'
  'RequestDisallowedByPolicy'                                    = 'A Deny policy refused a resource: fix the template, or set that entry to Audit in setup/policies.json and rerun setup.'
  'InUseSubnetCannotBeDeleted'                                   = 'A subnet in use is missing from modules/network.bicep (for example snet-appgw): restore it.'
  'ScopeLocked'                                                  = 'A lock blocks the change: the owner removes it.'
}

function Get-EaasErrorHint {
  # The hints whose error code appears in $Text.
  param([AllowEmptyString()][string]$Text)
  return , [string[]]@($Hints.Keys | Where-Object { $Text -match "(?s)$_" } | ForEach-Object { $Hints[$_] })
}

function Format-EaasError {
  # An ARM error object (or text) as one line: 'code: message' of the error and of each detail.
  param($Value)
  if ($Value -isnot [System.Collections.IDictionary]) { return (([string]$Value) -replace '\s+', ' ').Trim() }
  $inner = if ($Value['error'] -is [System.Collections.IDictionary]) { $Value['error'] } else { $Value }
  $parts = @("$($inner['code']): $($inner['message'])")
  $parts += @($inner['details'] | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { "$($_['code']): $($_['message'])" })
  return (($parts -join ' | ') -replace '\s+', ' ').Trim()
}

function Get-EaasRunText {
  # 'run <url> by <actor> | commit <sha7>' of the current GitHub Actions run, for the job summary.
  $sha = Get-EaasInput GITHUB_SHA
  return "run $env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID by $env:GITHUB_ACTOR | commit $($sha.Substring(0, [Math]::Min(7, $sha.Length)))"
}

function Write-EaasLog {
  # A GitHub annotation (error or warning) inside GitHub Actions, plain text elsewhere.
  param([ValidateSet('error', 'warning')][string]$Level, [string]$Message)
  $text = ($Message -replace '\s+', ' ').Trim()
  if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::${Level}::$text" } else { Write-Host "$($Level.ToUpperInvariant()): $text" }
}

function Format-EaasDetails {
  # A collapsed Markdown block for a long list; an empty list when there is nothing to show.
  param([string]$Title, [string[]]$Lines = @())
  if (-not $Lines) { return , [string[]]@() }
  return , [string[]](@("<details><summary>$Title</summary>", '', '```') + $Lines + @('```', '</details>', ''))
}

function Write-EaasSummary {
  # The run's job summary: a title, one line per non-empty fact, then the sections. Console output outside GitHub Actions.
  param([string]$Title, [System.Collections.IDictionary]$Facts, [string[]]$Sections = @())
  $lines = @("### $Title", '') + @(foreach ($key in $Facts.Keys) { if ($Facts[$key]) { "- **$($key):** $($Facts[$key])" } }) + @('') + $Sections
  if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $lines -Encoding utf8 }
  else { $lines | ForEach-Object { Write-Host $_ } }
}
