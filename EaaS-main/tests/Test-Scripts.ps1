#Requires -Version 7.4
# Offline checks of scripts/EaaS.psm1 and of the -ValidateOnly paths of Deploy-App.ps1 and Remove-App.ps1.
# No Azure access and no Pester: plain checks; exit 1 when any fails. Run: pwsh -NoProfile -File tests/Test-Scripts.ps1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/EaaS.psm1') -Force
$failed = [System.Collections.Generic.List[string]]::new()
$total = 0

function Assert-Check([string]$Name, [scriptblock]$Test) {
  # Records a failure when $Test returns false or throws. Check names never contain generated secrets.
  $script:total++
  try { if (-not (& $Test)) { $failed.Add($Name) } } catch { $failed.Add("$Name (threw: $($_.Exception.Message))") }
}
function Test-Throws([scriptblock]$Block) { try { $null = & $Block; $false } catch { $true } }

# 1. Every PowerShell file parses; the runtime scripts never use --debug and never write a password, key or token.
foreach ($file in Get-ChildItem -Path "$repo/scripts", "$repo/setup", $PSScriptRoot -Include '*.ps1', '*.psm1' -Recurse -ErrorAction Ignore) {
  Assert-Check "parse $($file.Name)" { $errors = $null; $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors); -not $errors }
}
foreach ($name in 'EaaS.psm1', 'Deploy-App.ps1', 'Remove-App.ps1') {
  $text = Get-Content -LiteralPath "$repo/scripts/$name" -Raw
  Assert-Check "$name never uses --debug" { $text -notmatch '--debug' }
  Assert-Check "$name never writes a secret variable" { $text -notmatch '(?im)\b(Write-(Host|Output|Information|Verbose|Warning)|Write-EaasLog)\b[^\r\n]*\$\w*(password|privatekey|token)\b' }
}
# The probe of Deploy-App.ps1 sets exactly the properties of existingType in modules/types.bicep (the template contract).
Assert-Check 'existing: Deploy-App.ps1 sets every property of existingType and no other' {
  $type = [regex]::Match((Get-Content -LiteralPath "$repo/modules/types.bicep" -Raw), '(?ms)^type existingType = \{(.*?)^\}').Groups[1].Value
  $probe = [regex]::Match((Get-Content -LiteralPath "$repo/scripts/Deploy-App.ps1" -Raw), '(?ms)\$existing = \[ordered\]@\{(.*?)^  \}').Groups[1].Value
  $declared = @([regex]::Matches($type, '(?m)^\s+(\w+)\??\s*:') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
  $set = @([regex]::Matches($probe, '(?m)^\s+(\w+)\s+=') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
  $declared.Count -gt 0 -and ($declared -join ',') -ceq ($set -join ',')
}
# Deploy-App.ps1 reads the location of the app's deployment record and deletes the record in one place, before
# What-If, where Test-EaasStaleRecord selects it (never the record of an existing app).
Assert-Check 'old record: Deploy-App.ps1 deletes it before What-If, only where Test-EaasStaleRecord selects it' {
  $text = Get-Content -LiteralPath "$repo/scripts/Deploy-App.ps1" -Raw
  $guarded = 'if \(Test-EaasStaleRecord \$recorded \$last \$location\) \{[^{}]*deployment sub delete'
  [regex]::Matches($text, 'deployment sub delete').Count -eq 1 -and $text -match $guarded -and
  $text -match '(?s)deployment sub delete.*deployment sub what-if' -and
  $text -match '\$recordQuery = .*location: location'
}

# 2. Input rules (workflow inputs and tier variables): accepted and refused samples.
$good = @{
  Tier = 'dev', 'prod'; Action = 'what-if', 'deploy'; Mode = 'plan', 'destroy'; App = 'billing', 'ab', 'a123456789', 'eaasdemo'
  Owner = 'team-billing', 'abc'; CostCenter = 'CC-1234', 'x', 'cc.1_2-3'; Group = '', 'none', '0a1b2c3d-0000-4000-8000-00000000abcd'
  Prefix = '', '10.16.0.0/20', '10.79.240.0/20'; Host = '', 'none', 'agw.example.com'; Guid = '0a1b2c3d-0000-4000-8000-00000000abcd'
  Location = 'eastus', 'westeurope2'; Email = 'team@example.com'; DbAdminType = 'Group', 'User'
  DbAdminName = 'eaas-dev-admins', 'EaaS Dev Admins', 'owner@example.com', "first.o'neil@example.onmicrosoft.com", 'a', ('a' * 128)
}
$bad = @{
  Tier = 'Dev', 'test'; Action = 'whatif'; Mode = 'delete'
  App = 'Billing', '1app', 'a', 'abcdefghijk', 'my-app', 'app_1', 'myazureapp', 'loginx', 'xboxa', '', 'eaas'
  Owner = 'Team', 'ab', 'team-', '-team', 'team_x', 'person@example.com', ('a' * 41); CostCenter = '', '-cc', 'cc 1', ('c' * 33)
  Group = 'None', '0A1B2C3D-0000-4000-8000-00000000ABCD', '00000000-0000-0000-0000-000000000000', 'abc'
  Prefix = '10.15.240.0/20', '10.80.0.0/20', '10.16.8.0/20', '10.16.0.0/21', '10.16.0.0', '192.168.0.0/20', 'none'
  Host = 'Agw.Example.com', 'example', 'a..b.com', '-a.example.com', 'http://x.example.com'
  Guid = '', 'none', '00000000-0000-0000-0000-000000000000', "0a1b2c3d-0000-4000-8000-00000000abcd`n"
  Location = 'East US', 'e', '1eastus'; Email = 'team', 'a@b', 'a,b@example.com', 'a b@example.com'
  DbAdminName = '', ' admins', '-admins', 'a;b', 'a"b', 'guest_example.com#EXT#@tenant.example.com', ('a' * 129), "admins`n"
  DbAdminType = '', 'group', 'user', 'ServicePrincipal', 'Group '
}
foreach ($kind in $good.Keys) { foreach ($value in $good[$kind]) { Assert-Check "rule $kind accepts '$value'" { Test-EaasValue $kind $value } } }
foreach ($kind in $bad.Keys) { foreach ($value in $bad[$kind]) { Assert-Check "rule $kind refuses '$($value -replace "`n", '\n')'" { -not (Test-EaasValue $kind $value) } } }

# 3. Address plan: first free /20 of the tier pool, overlap cases, pool bounds.
Assert-Check 'free prefix: empty subscription' { (Get-EaasFreePrefix -Tier dev -UsedPrefixes @()) -eq '10.16.0.0/20' }
Assert-Check 'free prefix: first slot taken' { (Get-EaasFreePrefix -Tier dev -UsedPrefixes '10.16.0.0/20') -eq '10.16.16.0/20' }
Assert-Check 'free prefix: gap reused' { (Get-EaasFreePrefix -Tier dev -UsedPrefixes '10.16.0.0/20', '10.16.32.0/20') -eq '10.16.16.0/20' }
Assert-Check 'free prefix: a /24 blocks its /20' { (Get-EaasFreePrefix -Tier qa -UsedPrefixes '10.32.4.0/24') -eq '10.32.16.0/20' }
Assert-Check 'free prefix: a /16 blocks 16 slots' { (Get-EaasFreePrefix -Tier uat -UsedPrefixes '10.48.0.0/16') -eq '10.49.0.0/20' }
Assert-Check 'free prefix: other tiers and IPv6 ignored' { (Get-EaasFreePrefix -Tier prod -UsedPrefixes 'fd00::/48', '10.16.0.0/12') -eq '10.64.0.0/20' }
Assert-Check 'free prefix: full pool refused' { Test-Throws { Get-EaasFreePrefix -Tier dev -UsedPrefixes '10.0.0.0/8' } }
Assert-Check 'overlap: listed' { (Get-EaasOverlap '10.16.0.0/20' @('10.16.15.0/24', '10.17.0.0/16', 'fd00::/48')) -join ',' -eq '10.16.15.0/24' }
Assert-Check 'pool: inside' { Test-EaasPrefixInPool dev '10.31.240.0/20' }
Assert-Check 'pool: outside' { -not (Test-EaasPrefixInPool qa '10.31.240.0/20') }

# 4. Instance ID and password rules. Generated values are never printed.
$ids = @(1..50 | ForEach-Object { New-EaasInstanceId })
Assert-Check 'instance ID: 4 lower-case hex characters' { -not @($ids | Where-Object { $_ -cnotmatch '^[0-9a-f]{4}$' }).Count }
Assert-Check 'instance ID: random' { @($ids | Sort-Object -Unique).Count -gt 40 }
$passwords = @(1..200 | ForEach-Object { New-EaasPassword })
Assert-Check 'password: 32 characters' { -not @($passwords | Where-Object { $_.Length -ne 32 }).Count }
Assert-Check 'password: starts with a letter, allowed characters only' { -not @($passwords | Where-Object { $_ -cnotmatch '^[A-Za-z][A-Za-z0-9!#*+\-.:=?_~]{31}$' }).Count }
Assert-Check 'password: upper, lower, digit and symbol in each' {
  -not @($passwords | Where-Object { $_ -cnotmatch '[A-Z]' -or $_ -cnotmatch '[a-z]' -or $_ -notmatch '\d' -or $_ -notmatch '[!#*+\-.:=?_~]' }).Count
}
Assert-Check 'password: unique' { [Collections.Generic.HashSet[string]]::new([string[]]$passwords).Count -eq 200 }

# 5. Sticky inputs: empty keeps, none clears, a value sets. Access groups: tier groups are optional ('' = not set).
Assert-Check 'sticky: empty keeps the recorded value' { (Resolve-EaasSticky '' 'recorded') -eq 'recorded' }
Assert-Check 'sticky: none clears' { (Resolve-EaasSticky 'none' 'recorded') -eq '' }
Assert-Check 'sticky: a value replaces' { (Resolve-EaasSticky 'new' 'recorded') -eq 'new' }
Assert-Check 'sticky: empty without a record stays empty' { (Resolve-EaasSticky '' '') -eq '' }
# The recorded value comes from the last deployment's parameters; the resource group tag must still match it.
$planted = 'e0000000-0000-4000-8000-000000000005'
Assert-Check 'record: empty input keeps the recorded value while the tag matches' { (Resolve-EaasRecordedSticky '' 'recorded' 'recorded' T rg) -eq 'recorded' }
Assert-Check 'record: a tag changed outside the pipeline stops an empty input (G-5)' {
  try { $null = Resolve-EaasRecordedSticky '' '' $planted EaasTeamAdminGroup rg-dev-billing; $false }
  catch { $_.Exception.Message.StartsWith('[G-5]') -and $_.Exception.Message.Contains('EaasTeamAdminGroup') }
}
Assert-Check 'record: a removed tag stops an empty input (G-5)' { Test-Throws { Resolve-EaasRecordedSticky '' 'recorded' '' T rg } }
Assert-Check 'record: an explicit value wins over a changed tag' { (Resolve-EaasRecordedSticky 'new' '' $planted T rg) -eq 'new' }
Assert-Check 'record: none clears despite a changed tag' { (Resolve-EaasRecordedSticky 'none' 'recorded' $planted T rg) -eq '' }
Assert-Check 'record: nothing recorded and no tag stays empty' { (Resolve-EaasRecordedSticky '' '' '' T rg) -eq '' }
# An old record in another region (AZURE_LOCATION changed): a new app deletes it once it is finished, because ARM
# refuses to reuse its name there; an existing app never loses its record.
foreach ($state in 'Succeeded', 'Failed', 'Canceled') {
  Assert-Check "old record: a new app deletes a $state one in another region" {
    Test-EaasStaleRecord $false @{ state = $state; location = 'centralus' } 'westus3'
  }
}
$moved, $running = @{ state = 'Succeeded'; location = 'centralus' }, @{ state = 'Running'; location = 'centralus' }
Assert-Check 'old record: an existing app keeps its record' { -not (Test-EaasStaleRecord $true $moved 'westus3') }
Assert-Check 'old record: a running one is never deleted' { -not (Test-EaasStaleRecord $false $running 'westus3') }
Assert-Check 'old record: kept in the same region (any case)' { -not (Test-EaasStaleRecord $false $moved 'CentralUS') }
Assert-Check 'old record: kept in the same region (display name)' {
  -not (Test-EaasStaleRecord $false @{ state = 'Succeeded'; location = 'West US 3' } 'westus3')
}
Assert-Check 'old record: no location to compare deletes nothing' { -not (Test-EaasStaleRecord $false $moved '') }
Assert-Check 'old record: nothing to delete without a record or its location' {
  -not (Test-EaasStaleRecord $false $null 'westus3') -and
  -not (Test-EaasStaleRecord $false @{ state = 'Failed' } 'westus3')
}
$tierAdmin, $tierReader = 'a0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000000002'
$teamAdmin, $teamReader = 'c0000000-0000-4000-8000-000000000003', 'd0000000-0000-4000-8000-000000000004'
Assert-Check 'groups: none set' { -not (Test-Throws { Assert-EaasGroups '' '' '' '' }) }
Assert-Check 'groups: team groups without tier groups' { -not (Test-Throws { Assert-EaasGroups '' '' $teamAdmin $teamReader }) }
Assert-Check 'groups: four different groups' { -not (Test-Throws { Assert-EaasGroups $tierAdmin $tierReader $teamAdmin $teamReader }) }
Assert-Check 'groups: team admin equal to the tier admin group refused' { Test-Throws { Assert-EaasGroups $tierAdmin '' $tierAdmin '' } }
Assert-Check 'groups: team reader equal to the tier reader group refused' { Test-Throws { Assert-EaasGroups '' $tierReader '' $tierReader } }
Assert-Check 'groups: team admin equal to the tier reader group refused' { Test-Throws { Assert-EaasGroups $tierAdmin $tierReader $tierReader '' } }
Assert-Check 'groups: team admin equal to team reader refused' { Test-Throws { Assert-EaasGroups '' '' $teamAdmin $teamAdmin } }
Assert-Check 'groups: tier admin equal to tier reader refused' { Test-Throws { Assert-EaasGroups $tierAdmin $tierAdmin '' '' } }
Assert-Check 'groups: a recorded team group that is not a GUID refused' { Test-Throws { Assert-EaasGroups '' '' 'eaas-team' '' } }

# 6. Subscription guard G-3: the tag EaasTier is one tier or a comma-separated list; elements match exactly.
Assert-Check "tier tag: 'dev' lists dev" { Test-EaasTierTag 'dev' 'dev' }
Assert-Check "tier tag: 'dev,uat,prod' lists uat" { Test-EaasTierTag 'dev,uat,prod' 'uat' }
Assert-Check "tier tag: 'dev,uat,prod' lists prod" { Test-EaasTierTag 'dev,uat,prod' 'prod' }
foreach ($case in @('dev,uat', 'prod'), @('Dev', 'dev'), @('dev, uat', 'uat'), @('', 'dev'), @('development', 'dev'), @('dev;uat', 'uat'), @('dev,,uat', '')) {
  Assert-Check "tier tag: '$($case[0])' does not list '$($case[1])'" { -not (Test-EaasTierTag $case[0] $case[1]) }
}

# 7. ALLOWED_IP_RANGES: public IPv4 only, /16 to /32 but not /31, at most 20; empty means closed.
Assert-Check 'ranges: empty is closed' { (ConvertTo-EaasAllowedRanges '').Count -eq 0 }
Assert-Check 'ranges: list trimmed' { (ConvertTo-EaasAllowedRanges ' 203.0.113.7, 198.51.100.0/24 ,203.0.113.8/32') -join ';' -eq '203.0.113.7;198.51.100.0/24;203.0.113.8/32' }
Assert-Check 'ranges: edges of private blocks accepted' { (ConvertTo-EaasAllowedRanges '172.15.255.255,172.32.0.1,100.128.0.1').Count -eq 3 }
Assert-Check 'ranges: 20 entries accepted' { (ConvertTo-EaasAllowedRanges ((1..20 | ForEach-Object { "203.0.113.$_" }) -join ',')).Count -eq 20 }
Assert-Check 'ranges: 21 entries refused' { Test-Throws { ConvertTo-EaasAllowedRanges ((1..21 | ForEach-Object { "203.0.113.$_" }) -join ',') } }
foreach ($entry in '10.1.2.3', '172.16.0.0/16', '172.31.255.1', '192.168.1.0/24', '100.64.0.1', '127.0.0.1', '169.254.1.1', '0.1.2.3',
  '203.0.113.0/31', '203.0.113.256', '256.1.1.1', '203.0.113.0/15', '203.0.113.5/24', 'example.com', '2001:db8::/32') {
  Assert-Check "ranges: '$entry' refused" { Test-Throws { ConvertTo-EaasAllowedRanges "203.0.113.9,$entry" } }
}

# 8. Access reconcile: only pipeline-owned group grants at exactly the group scope are removed. The desired set is
#    empty when no group is set, and then every pipeline-owned grant goes.
$scope = '/subscriptions/00000000-0000-4000-8000-000000000001/resourceGroups/rg-dev-billing'
function New-Grant([string]$Name, [string]$Principal, [string]$Role, [string]$Type = 'Group', $Description = 'eaas-managed', [string]$At = $scope) {
  @{ id = "$At/providers/Microsoft.Authorization/roleAssignments/$Name"; name = $Name
    properties = @{ scope = $At; principalId = $Principal; principalType = $Type; description = $Description; roleDefinitionId = "/providers/Microsoft.Authorization/roleDefinitions/$Role" } }
}
$grants = @(
  New-Grant 'n1' 'g1' 'r1'                                  # kept by name
  New-Grant 'n2' 'g2' 'r1' -At $scope.ToUpperInvariant()    # stale (scope compared without case)
  New-Grant 'n3' 'g3' 'r1' -Type 'User'                     # not a group: never touched
  New-Grant 'n4' 'g4' 'r1' -Description $null               # made by hand: never touched
  New-Grant 'n5' 'g5' 'r1' -At '/subscriptions/00000000-0000-4000-8000-000000000001'   # other scope: never touched
  New-Grant 'n6' 'g6' 'r2'                                  # kept by its group/role pair (What-If preview)
)
Assert-Check 'reconcile: only the dropped grant is stale' { @(Select-EaasStaleAssignment -Assignments $grants -Scope $scope -Keep 'n1', 'g6/r2').name -join ',' -eq 'n2' }
Assert-Check 'reconcile: an empty desired set selects every pipeline-owned grant' { @(Select-EaasStaleAssignment -Assignments $grants -Scope $scope -Keep @()).name -join ',' -eq 'n1,n2,n6' }
Assert-Check 'reconcile: no desired set given selects every pipeline-owned grant' { @(Select-EaasStaleAssignment -Assignments $grants -Scope $scope).name -join ',' -eq 'n1,n2,n6' }
Assert-Check 'reconcile: nothing to remove when the group holds no grants' { @(Select-EaasStaleAssignment -Assignments @() -Scope $scope -Keep @()).Count -eq 0 }
$roles = Get-Content -LiteralPath "$repo/modules/roles.json" -Raw | ConvertFrom-Json -AsHashtable
$perAdmin, $perReader = @($roles['groupKinds']['admin']).Count, @($roles['groupKinds']['reader']).Count
Assert-Check 'grant count: no group set, none expected' { (Get-EaasGrantCount $roles @('', '') @('', '')) -eq 0 }
Assert-Check 'grant count: the tier admin group only' { (Get-EaasGrantCount $roles @('g1', '') @('', '')) -eq $perAdmin }
Assert-Check 'grant count: two admin and two reader groups' { (Get-EaasGrantCount $roles @('g1', 'g2') @('g3', 'g4')) -eq (2 * $perAdmin + 2 * $perReader) }
$adminRoleIds = [string[]]@($roles['groupKinds']['admin'] | ForEach-Object { $roles['roles'][$_] })
$contributor, $reader = $roles['roles']['Contributor'], $roles['roles']['Reader']
$removed = @(
  New-Grant 'x1' 'old-tier-admin' $contributor    # a dropped admin group
  New-Grant 'x2' 'old-reader' $reader             # a dropped reader group: it never had a Cosmos DB grant
  New-Grant 'x3' 'still-admin' $contributor       # still an admin group in this request
)
Assert-Check 'dropped admins: removed admin grants and the previous team admin, minus current admins' {
  (Get-EaasDroppedAdminGroup -Removed $removed -AdminRoleIds $adminRoleIds -Previous 'old-team-admin' -AdminGroups 'still-admin') -join ',' -eq 'old-team-admin,old-tier-admin'
}
Assert-Check 'dropped admins: none when nothing changed' { (Get-EaasDroppedAdminGroup -AdminRoleIds $adminRoleIds -Previous 'g1' -AdminGroups 'g1').Count -eq 0 }
Assert-Check 'dropped admins: an empty previous tag is ignored' { (Get-EaasDroppedAdminGroup -AdminRoleIds $adminRoleIds -Previous '').Count -eq 0 }
# roles.json: every role a list names has an ID; a retired group role is no longer in a group kind.
$named = @($roles['groupKinds']['admin']) + @($roles['groupKinds']['reader']) + @($roles['servicePrincipalRoles']) + @(if ($roles.Contains('retiredGroupRoles')) { $roles['retiredGroupRoles'] })
Assert-Check 'roles.json: every listed role has an ID in roles' { -not @($named | Where-Object { $_ -and -not $roles['roles'].Contains($_) }).Count }
Assert-Check 'roles.json: a retired group role is in no group kind' {
  -not @(@(if ($roles.Contains('retiredGroupRoles')) { $roles['retiredGroupRoles'] }) | Where-Object { $_ -and $_ -in (@($roles['groupKinds']['admin']) + @($roles['groupKinds']['reader'])) }).Count
}

# 8b. What else belongs to an app: only the groups Azure creates for it, and the firewall rules of removed list entries.
foreach ($name in 'rg-dev-billing-aks-nodes', 'rg-dev-billing-cae-infra', 'rg-prod-billing-dbw-managed', 'rg-dev-billing-rp-1', 'rg-dev-billing-rp-12') {
  Assert-Check "Azure-created group: $name" { Test-EaasAzureGroup $name ($name -replace '-(aks-nodes|cae-infra|dbw-managed|rp-\d+)$', '') }
}
foreach ($case in @('rg-dev-eaas-platform', 'rg-dev-eaas'), @('rg-dev-billing-cicd', 'rg-dev-billing'), @('rg-dev-billing', 'rg-dev-billing'),
  @('rg-dev-billing2-aks-nodes', 'rg-dev-billing'), @('rg-dev-billing-rp-', 'rg-dev-billing'), @('', 'rg-dev-billing')) {
  Assert-Check "not an Azure-created group of $($case[1]): '$($case[0])'" { -not (Test-EaasAzureGroup $case[0] $case[1]) }
}
$ruleNames = 'allowed-ip-range-0', 'allowed-ip-range-1', 'allowed-ip-range-2', 'nat-gateway-egress', 'handmade', 'allowed-ip-range-x', 'Allowed-ip-range-5'
Assert-Check 'firewall: one entry left, rules 1 and 2 are stale' { (Select-EaasStaleFirewallRule $ruleNames 1) -join ',' -eq 'allowed-ip-range-1,allowed-ip-range-2' }
Assert-Check 'firewall: an empty list leaves every range rule stale' { (Select-EaasStaleFirewallRule $ruleNames 0) -join ',' -eq 'allowed-ip-range-0,allowed-ip-range-1,allowed-ip-range-2' }
Assert-Check 'firewall: nothing stale when every rule has its entry' { (Select-EaasStaleFirewallRule $ruleNames 3).Count -eq 0 }
Assert-Check 'firewall: no rules, nothing stale' { (Select-EaasStaleFirewallRule @() 0).Count -eq 0 }

# 9. Reporting and file helpers.
Assert-Check 'hint: quota' { (Get-EaasErrorHint 'OperationNotAllowed: results in exceeding approved Total Regional Cores quota') -join '' -like 'Request quota*' }
Assert-Check 'hint: role assignment condition' { (Get-EaasErrorHint 'AuthorizationFailed: ... Microsoft.Authorization/roleAssignments/write over scope') -like "*condition*" }
Assert-Check 'hint: a removal the condition refuses names retiredGroupRoles' {
  $hints = Get-EaasErrorHint 'AuthorizationFailed ... Microsoft.Authorization/roleAssignments/delete ... because of the condition'
  $hints.Count -eq 1 -and $hints[0] -like '*retiredGroupRoles*'
}
Assert-Check 'hint: a create-time change names deploy_cleanup_env' { (Get-EaasErrorHint 'PropertyChangeNotAllowed: x') -join '' -like '*deploy_cleanup_env*' }
Assert-Check 'hint: none for an unknown code' { (Get-EaasErrorHint 'SomethingElse: no').Count -eq 0 }
Assert-Check 'error text: code, message and details' { (Format-EaasError @{ error = @{ code = 'A'; message = 'b'; details = @(@{ code = 'C'; message = 'd' }) } }) -eq 'A: b | C: d' }
$savedActions = $env:GITHUB_ACTIONS
$env:GITHUB_ACTIONS = 'true'
Assert-Check 'mask: one ::add-mask:: per line in GitHub Actions' { @(Add-EaasMask "line-one`nline-two" 6>&1 | ForEach-Object { "$_" }) -join ',' -eq '::add-mask::line-one,::add-mask::line-two' }
$env:GITHUB_ACTIONS = $null
Assert-Check 'mask: silent outside GitHub Actions' { -not @(Add-EaasMask 'value' 6>&1).Count }
$env:GITHUB_ACTIONS = $savedActions
$secretFile = Join-Path ([IO.Path]::GetTempPath()) "eaas-test-$PID.json"
try {
  Write-EaasSecretFile $secretFile 'content'
  Assert-Check 'secret file: written' { (Get-Content -LiteralPath $secretFile -Raw) -eq 'content' }
  if (-not $IsWindows) { Assert-Check 'secret file: mode 600' { (Get-Item -LiteralPath $secretFile).UnixFileMode -eq [IO.UnixFileMode]'UserRead, UserWrite' } }
}
finally { Remove-Item -LiteralPath $secretFile -Force -ErrorAction Ignore }

# 10. -ValidateOnly with sample environments (no Azure access): exit 0 when valid, 1 when refused. The base sample is a
#     sandbox tier: no PIM groups, and the user who ran setup as the database admin.
$sample = [ordered]@{
  EAAS_ACTION = 'what-if'; EAAS_TIER = 'dev'; EAAS_APP = 'billing'; EAAS_OWNER = 'team-billing'; EAAS_COST_CENTER = 'CC-1234'
  EAAS_TEAM_ADMIN_GROUP = ''; EAAS_TEAM_READER_GROUP = 'none'; EAAS_ADDRESS_PREFIX = ''; EAAS_ORIGIN_HOST = ''; EAAS_CONFIRM = ''; EAAS_MODE = 'plan'
  AZURE_CLIENT_ID = '11111111-1111-4111-8111-111111111111'; AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
  AZURE_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'; AZURE_LOCATION = 'eastus'
  DB_ADMIN_OBJECT_ID = '66666666-6666-4666-8666-666666666666'; DB_ADMIN_NAME = 'owner@example.com'; DB_ADMIN_TYPE = 'User'
  PIM_ADMIN_GROUP_ID = ''; PIM_READER_GROUP_ID = ''; ALLOWED_IP_RANGES = '203.0.113.0/24'; ALERT_EMAIL = ''
  GITHUB_REF = 'refs/heads/main'; GITHUB_ACTIONS = ''; GITHUB_STEP_SUMMARY = ''
}
function Invoke-Validate([string]$Script, [hashtable]$Change) {
  # Exit code of '<Script> -ValidateOnly' in a child pwsh with the sample environment changed by $Change.
  $saved = @{}
  foreach ($key in @($sample.Keys) + @($Change.Keys)) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
  try {
    foreach ($key in $sample.Keys) { [Environment]::SetEnvironmentVariable($key, $sample[$key]) }
    foreach ($key in $Change.Keys) { [Environment]::SetEnvironmentVariable($key, $Change[$key]) }
    $null = & ([Environment]::ProcessPath) -NoProfile -File "$repo/scripts/$Script" -ValidateOnly 2>&1
    return $LASTEXITCODE
  }
  finally { foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
}
$adminGroup, $readerGroup = '44444444-4444-4444-8444-444444444444', '77777777-7777-4777-8777-777777777777'
$teamA, $teamB = '55555555-5555-4555-8555-555555555555', '88888888-8888-4888-8888-888888888888'
$withGroups = @{ PIM_ADMIN_GROUP_ID = $adminGroup; PIM_READER_GROUP_ID = $readerGroup; DB_ADMIN_OBJECT_ID = $adminGroup; DB_ADMIN_NAME = 'eaas-dev-admins'; DB_ADMIN_TYPE = 'Group' }
$cases = @(
  @('Deploy-App.ps1', 0, 'sandbox sample (no PIM groups, a user as database admin)', @{}),
  @('Deploy-App.ps1', 0, 'PIM groups and a group as database admin', $withGroups),
  @('Deploy-App.ps1', 0, 'prod what-if', @{ EAAS_TIER = 'prod' }),
  @('Deploy-App.ps1', 1, 'prod deploy without confirm', @{ EAAS_TIER = 'prod'; EAAS_ACTION = 'deploy' }),
  @('Deploy-App.ps1', 0, 'prod deploy with confirm', @{ EAAS_TIER = 'prod'; EAAS_ACTION = 'deploy'; EAAS_CONFIRM = 'deploy-prod-billing' }),
  @('Deploy-App.ps1', 1, 'invalid app name', @{ EAAS_APP = 'Billing' }),
  @('Deploy-App.ps1', 1, 'reserved app name eaas', @{ EAAS_APP = 'eaas' }),
  @('Deploy-App.ps1', 1, 'branch other than main', @{ GITHUB_REF = 'refs/heads/feature' }),
  @('Deploy-App.ps1', 1, 'missing DB_ADMIN_OBJECT_ID', @{ DB_ADMIN_OBJECT_ID = '' }),
  @('Deploy-App.ps1', 1, 'all-zero DB_ADMIN_OBJECT_ID', @{ DB_ADMIN_OBJECT_ID = '00000000-0000-0000-0000-000000000000' }),
  @('Deploy-App.ps1', 0, 'DB_ADMIN_OBJECT_ID trimmed and lower-cased', @{ DB_ADMIN_OBJECT_ID = ' 66666666-6666-4666-8666-66666666ABCD ' }),
  @('Deploy-App.ps1', 1, 'missing DB_ADMIN_NAME', @{ DB_ADMIN_NAME = '' }),
  @('Deploy-App.ps1', 1, 'guest UPN as DB_ADMIN_NAME', @{ DB_ADMIN_NAME = 'owner_example.com#EXT#@tenant.example.com' }),
  @('Deploy-App.ps1', 1, 'missing DB_ADMIN_TYPE', @{ DB_ADMIN_TYPE = '' }),
  @('Deploy-App.ps1', 1, 'DB_ADMIN_TYPE in lower case', @{ DB_ADMIN_TYPE = 'user' }),
  @('Deploy-App.ps1', 1, 'PIM_ADMIN_GROUP_ID not a GUID', @{ PIM_ADMIN_GROUP_ID = 'eaas-dev-admins' }),
  @('Deploy-App.ps1', 1, 'PIM_READER_GROUP_ID all zeros', @{ PIM_READER_GROUP_ID = '00000000-0000-0000-0000-000000000000' }),
  @('Deploy-App.ps1', 1, 'PIM admin and reader groups equal', @{ PIM_ADMIN_GROUP_ID = $adminGroup; PIM_READER_GROUP_ID = $adminGroup }),
  @('Deploy-App.ps1', 1, 'team group equal to the tier admin group', ($withGroups + @{ EAAS_TEAM_ADMIN_GROUP = $adminGroup })),
  @('Deploy-App.ps1', 0, 'team groups without tier groups', @{ EAAS_TEAM_ADMIN_GROUP = $teamA; EAAS_TEAM_READER_GROUP = $teamB }),
  @('Deploy-App.ps1', 0, 'team group trimmed and lower-cased', @{ EAAS_TEAM_ADMIN_GROUP = ' 55555555-5555-4555-8555-55555555AAAA ' }),
  @('Deploy-App.ps1', 1, 'team admin equal to team reader', @{ EAAS_TEAM_ADMIN_GROUP = $teamA; EAAS_TEAM_READER_GROUP = $teamA }),
  @('Deploy-App.ps1', 1, 'private allowed range', @{ ALLOWED_IP_RANGES = '10.1.0.0/16' }),
  @('Deploy-App.ps1', 1, 'origin host in dev', @{ EAAS_ORIGIN_HOST = 'agw.example.com' }),
  @('Deploy-App.ps1', 0, 'origin host in uat', @{ EAAS_TIER = 'uat'; EAAS_ORIGIN_HOST = 'agw.example.com' }),
  @('Deploy-App.ps1', 1, 'prefix outside the tier pool', @{ EAAS_ADDRESS_PREFIX = '10.32.0.0/20' }),
  @('Remove-App.ps1', 0, 'plan', @{}),
  @('Remove-App.ps1', 1, 'destroy with a wrong confirm', @{ EAAS_MODE = 'destroy'; EAAS_CONFIRM = 'destroy-dev-other' }),
  @('Remove-App.ps1', 0, 'destroy with the right confirm', @{ EAAS_MODE = 'destroy'; EAAS_CONFIRM = 'destroy-dev-billing' }),
  @('Remove-App.ps1', 1, 'branch other than main', @{ GITHUB_REF = 'refs/heads/feature' }),
  @('Remove-App.ps1', 1, 'reserved app name eaas', @{ EAAS_APP = 'eaas'; EAAS_MODE = 'destroy'; EAAS_CONFIRM = 'destroy-dev-eaas' })
)
foreach ($case in $cases) { Assert-Check "$($case[0]) -ValidateOnly, $($case[2]): exit $($case[1])" { (Invoke-Validate $case[0] $case[3]) -eq $case[1] } }

Write-Host "$($total - $failed.Count) of $total checks passed."
if ($failed.Count) { $failed | ForEach-Object { Write-Host "FAILED: $_" }; exit 1 }
exit 0
