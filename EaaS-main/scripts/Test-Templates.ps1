#Requires -Version 7.4
# Offline checks of the Bicep templates (CI bicep job; locally: pwsh -NoProfile -File scripts/Test-Templates.ps1).
#   1. Lint: modules/*.bicep, setup/*.bicep, environments/naming.bicep and the four tier files report nothing.
#   2. Build: the four tier files and setup/tier-baseline.bicep compile, and so do the fixtures tests/*.bicepparam.
#   3. Size: each compiled tier template stays under 3.5 MB without indentation (ARM refuses 4 MB).
#   4. No hard-coded subscription ID in the templates, the fixtures or the JSON data next to them.
#   5. Role allow-list on the compiled tier templates: every GUID in them is a role from modules/roles.json, and every
#      role assignment sets principalType Group or ServicePrincipal, the only types the deploy identity may grant.
#      setup/ is exempt: its baseline grants the deploy identity Contributor and RBAC Administrator.
# Needs the bicep CLI on PATH and no Azure access. Exit code 0 when every check passes, otherwise 1.
[CmdletBinding()]
param(
  # Number of bicep processes that run at the same time.
  [ValidateRange(1, 16)]
  [int]$ThrottleLimit = 4
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$repo = Split-Path -Parent $PSScriptRoot
$tiers = 'dev', 'qa', 'uat', 'prod'
$guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
# Cosmos DB Built-in Data Contributor: a Cosmos DB data-plane role (sqlRoleDefinitions), not an Azure RBAC role.
$cosmosDataRole = '00000000-0000-0000-0000-000000000002'
$failures = [System.Collections.Generic.List[string]]::new()

function Get-RepoPath([string]$Path) { [IO.Path]::GetRelativePath($repo, $Path) -replace '\\', '/' }

function Find-File([string[]]$Pattern) {
  @(Get-ChildItem -Path ($Pattern | ForEach-Object { Join-Path $repo $_ }) -File | ForEach-Object FullName)
}

function Add-Failure([string]$Text, [string[]]$Detail = @()) {
  $failures.Add($Text)
  Write-Host $(if ($env:GITHUB_ACTIONS -eq 'true') { "::error::$Text" } else { "FAILED: $Text" })
  foreach ($line in @($Detail | Select-Object -First 20)) { Write-Host "    $line" }
}

function Get-RoleAssignment($Node) {
  # Every role assignment in a compiled template, nested deployments included. PSBase avoids a JSON key named 'values'.
  if ($Node -is [System.Collections.IDictionary]) {
    if ($Node['type'] -eq 'Microsoft.Authorization/roleAssignments' -and -not $Node['existing']) { $Node }
    foreach ($value in $Node.PSBase.Values) { Get-RoleAssignment $value }
  }
  elseif ($Node -is [System.Collections.IList]) { foreach ($item in $Node) { Get-RoleAssignment $item } }
}

$bicep = Get-Command bicep -CommandType Application -ErrorAction Ignore | Select-Object -First 1 -ExpandProperty Source
if (-not $bicep) { Write-Host 'bicep is not on PATH (CI installs it with .github/actions/setup-bicep).'; exit 1 }
Write-Host "Using $(& $bicep --version)"

$tierFiles = @($tiers | ForEach-Object { Join-Path $repo "environments/$_.bicep" })
$templates = @(Find-File 'modules/*.bicep', 'setup/*.bicep') + (Join-Path $repo 'environments/naming.bicep') + $tierFiles
$entries = $tierFiles + (Join-Path $repo 'setup/tier-baseline.bicep')
$fixtures = @(Find-File 'tests/*.bicepparam')

# 1-2. One bicep process per check, a few at a time. bicep writes every diagnostic, warnings included, to stderr, so a
# check passes when bicep exits 0 and writes nothing there; lint must print nothing at all. The output of build-params
# holds parameter values and is never printed.
$checks = @($templates | ForEach-Object { @{ Verb = 'lint'; File = $_ } }) +
  @($entries | ForEach-Object { @{ Verb = 'build'; File = $_ } }) +
  @($fixtures | ForEach-Object { @{ Verb = 'build-params'; File = $_ } })
for ($i = 0; $i -lt $checks.Count; $i++) { $checks[$i].Index = $i }
Write-Host "bicep lint: $($templates.Count) files, build: $($entries.Count), build-params: $($fixtures.Count)"
$results = @($checks | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
    $check = $_
    $arguments = @($check.Verb, $check.File) + @(if ($check.Verb -ne 'lint') { '--stdout' })
    $lines = @(& $using:bicep @arguments 2>&1)
    $exitCode = $LASTEXITCODE
    $stderr = @($lines | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stdout = @($lines | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    [pscustomobject]@{
      Index    = $check.Index
      Verb     = $check.Verb
      File     = $check.File
      ExitCode = $exitCode
      Failed   = $exitCode -ne 0 -or $stderr.Count -gt 0 -or ($check.Verb -eq 'lint' -and $stdout.Count -gt 0)
      Report   = @(if ($check.Verb -eq 'lint') { $stderr + $stdout } else { $stderr })
      Json     = @(if ($check.Verb -eq 'build') { $stdout })
    }
  })
# A module's diagnostic also appears in every template and fixture that uses it: print it once, at its first check.
$printed = [System.Collections.Generic.HashSet[string]]::new()
foreach ($result in @($results | Where-Object Failed | Sort-Object Index)) {
  $new = @($result.Report | Where-Object { $printed.Add($_) })
  $note = if ($result.ExitCode) { " (exit code $($result.ExitCode))" } else { '' }
  if ($result.Report.Count -and -not $new.Count) { $note += ' (same diagnostics as above)' }
  Add-Failure "bicep $($result.Verb) $(Get-RepoPath $result.File)$note" $new
}

# 3 and 5. Size and role allow-list of each compiled tier template.
$roles = (Get-Content -LiteralPath (Join-Path $repo 'modules/roles.json') -Raw | ConvertFrom-Json -AsHashtable)['roles']
$roleIds = @($roles.Values | ForEach-Object { "$_".ToLowerInvariant() })
foreach ($tier in $tiers) {
  # Also after warnings, which are reported above: only a build without output skips these checks.
  $build = $results | Where-Object { $_.Verb -eq 'build' -and $_.File -eq (Join-Path $repo "environments/$tier.bicep") }
  if (-not $build -or $build.ExitCode -ne 0 -or -not $build.Json.Count) { continue }
  $name = "compiled environments/$tier.bicep"
  # Without indentation and line breaks, close to what the Azure CLI sends. JSON strings never span lines.
  $compactBytes = [Text.Encoding]::UTF8.GetByteCount((@($build.Json) | ForEach-Object Trim) -join '')
  if ($compactBytes -ge 3.5MB) { Add-Failure ('size: {0} is {1:N2} MB without indentation (limit 3.5 MB)' -f $name, ($compactBytes / 1MB)) }
  $json = $build.Json -join "`n"
  $unknown = @([regex]::Matches($json, $guid) | ForEach-Object { $_.Value.ToLowerInvariant() } |
      Where-Object { $_ -notin $roleIds -and $_ -ne $cosmosDataRole } | Sort-Object -Unique)
  if ($unknown.Count) { Add-Failure "roles: $name contains GUIDs that are not roles in modules/roles.json: $($unknown -join ', ')" }
  $assignments = @(Get-RoleAssignment ($json | ConvertFrom-Json -AsHashtable))
  $wrongType = @($assignments | Where-Object {
      -not ($_['properties'] -is [System.Collections.IDictionary] -and $_['properties']['principalType'] -in 'Group', 'ServicePrincipal')
    })
  if ($wrongType.Count) { Add-Failure "roles: $name has $($wrongType.Count) role assignment(s) without principalType Group or ServicePrincipal" }
  Write-Host ('  {0,-5} {1,5:N0} KB without indentation, {2} role assignments' -f $tier, ($compactBytes / 1KB), $assignments.Count)
}

# 4. Hard-coded subscription IDs (the all-zero placeholder is allowed).
$scanned = $templates + $fixtures + @(Find-File 'modules/*.json', 'setup/*.json')
foreach ($file in @($scanned | Where-Object { Test-Path -LiteralPath $_ })) {
  foreach ($match in [regex]::Matches([IO.File]::ReadAllText($file), "(?i)/subscriptions/($guid)")) {
    if ($match.Groups[1].Value -ne '00000000-0000-0000-0000-000000000000') {
      Add-Failure "subscription ID: $(Get-RepoPath $file) contains $($match.Value)"
    }
  }
}

if ($failures.Count) {
  Write-Host "`n$($failures.Count) check(s) failed."
  exit 1
}
Write-Host "`nAll template checks passed."
exit 0
