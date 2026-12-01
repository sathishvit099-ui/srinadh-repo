#Requires -Version 7.4
# Removes one app's resource group rg-<env>-<app> and cleans up what Azure keeps afterwards (run by deploy_cleanup_env).
# Mode plan (the default) only reads and reports; mode destroy stops VM backups, deletes the group and purges OpenAI.
[CmdletBinding()]
param(
  # Validate the inputs only, without Azure access (the check job of deploy_cleanup_env).
  [switch]$ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'EaaS.psm1') -Force

$started = $lastLogin = Get-Date
$tier = $app = '?'
$status = 'FAILED'
$facts = [ordered]@{ Request = ''; Resources = ''; Backup = '' }
$sections = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()
$removed = [System.Collections.Generic.List[string]]::new()    # deleted or purged (plan: would be)
$kept = [System.Collections.Generic.List[string]]::new()       # what remains afterwards, with dates

function Format-Date($Value) { $date = ConvertTo-EaasDate $Value; if ($date) { $date.ToString('yyyy-MM-dd') } else { 'unknown' } }

function Complete-Cleanup {
  # Steps 11-13 once the app group is gone (or holds only its vault): orphaned platform groups are deleted, soft-deleted
  # OpenAI accounts purged (the name stays blocked 48 hours otherwise), soft-deleted Key Vaults only reported.
  param([switch]$Plan)
  $verb = if ($Plan) { 'would be' } else { 'being' }
  # Only the groups Azure creates for the app; another group whose name starts the same (rg-<tier>-eaas-platform) is not.
  $groups = @(Invoke-EaasAzJson group list --query "[?starts_with(name, '$rgName-')].{name:name, tags:tags}" | Where-Object { Test-EaasAzureGroup $_['name'] $rgName })
  foreach ($group in $groups) {
    $groupTags = ConvertTo-EaasTags $group['tags']
    $orphan = ($group['name'] -eq "$rgName-cae-infra" -and $groupTags['Application'] -ceq $app -and $groupTags['Environment'] -ceq $tier) -or
      $group['name'] -match "^$rgName-rp-\d+$"
    if (-not $orphan) { $kept.Add("$($group['name']) (goes with its parent service)"); continue }
    if (-not $Plan) { $null = Invoke-EaasAz group delete -n $group['name'] --yes --no-wait }
    $removed.Add("$($group['name']) ($verb deleted)")
  }
  $accounts = @(Invoke-EaasAzJson cognitiveservices account list-deleted)
  foreach ($account in $accounts | Where-Object { $_['name'] -like "oai-$app-$tier-*" -and $_['id'] -like "*/resourceGroups/$rgName/*" }) {
    if (-not $Plan) { $null = Invoke-EaasAz cognitiveservices account purge -l $account['location'] -g $rgName -n $account['name'] }
    $removed.Add("$($account['name']) ($verb purged)")
  }
  foreach ($vault in @(Invoke-EaasAzJson keyvault list-deleted --resource-type vault) | Where-Object { $_['name'] -like "kv-$app-$tier-*" }) {
    $kept.Add("Key Vault $($vault['name']) soft-deleted until $(Format-Date (Get-EaasField $vault 'scheduledPurgeDate')) (purge protection; never purged or recovered)")
  }
}

try {
  # 1. Inputs (G-1), branch (G-2), subscription guard (G-3).
  $tier = Assert-EaasInput EAAS_TIER Tier -Required
  $app = Assert-EaasInput EAAS_APP App -Required
  $mode = Assert-EaasInput EAAS_MODE Mode -Required
  if ($mode -eq 'destroy' -and (Get-EaasInput EAAS_CONFIRM) -cne "destroy-$tier-$app") { throw "[G-1] Mode destroy needs confirm = destroy-$tier-$app." }
  if ((Get-EaasInput GITHUB_REF) -cne 'refs/heads/main') { throw '[G-2] deploy_cleanup_env runs only from main (GITHUB_REF must be refs/heads/main).' }
  $facts['Request'] = "app $app | mode $mode | $(Get-EaasRunText)"
  if ($ValidateOnly) { Write-Host "Inputs are valid ($tier, $app, $mode)."; $status = 'VALID'; exit 0 }
  $sub = Assert-EaasInput AZURE_SUBSCRIPTION_ID Guid -Required -Lower
  $null = Assert-EaasInput AZURE_CLIENT_ID Guid -Required -Lower
  $null = Assert-EaasInput AZURE_TENANT_ID Guid -Required -Lower
  $null = Invoke-EaasAz account set --subscription $sub
  $subscriptionTiers = Invoke-EaasAz tag list --resource-id "/subscriptions/$sub" --query properties.tags.EaasTier -o tsv
  if (-not (Test-EaasTierTag $subscriptionTiers $tier)) {
    throw "[G-3] Subscription $sub is tagged EaasTier='$subscriptionTiers', which does not list '$tier': check AZURE_SUBSCRIPTION_ID or run setup."
  }
  $rgName = "rg-$tier-$app"
  $rgId = "/subscriptions/$sub/resourceGroups/$rgName"

  # 2. Group missing: a rerun only finishes the clean-up of an earlier destroy.
  $rg = Invoke-EaasAzJson group show -n $rgName
  if (-not $rg) {
    Write-Host "$rgName does not exist; finishing the clean-up only."
    Complete-Cleanup -Plan:($mode -eq 'plan')
    $status = if ($mode -eq 'plan') { 'PLAN (group already deleted)' } else { 'CLEAN-UP FINISHED' }
    exit 0
  }

  # 3. Ownership (G-5): only groups that EaaS created for this app and tier.
  $tags = ConvertTo-EaasTags $rg['tags']
  if ($tags['ManagedBy'] -cne 'EaaS' -or $tags['Application'] -cne $app -or $tags['Environment'] -cne $tier) {
    throw "[G-5] $rgName was not created by EaaS for $app in $tier (tags ManagedBy, Application, Environment): it is never destroyed by this pipeline."
  }

  # 4. Locks on the group, its resources, the groups Azure created for it or the subscription stop the run; only the
  #    owner removes them. A lock in another group whose name only starts the same (rg-<tier>-eaas-platform) does not count.
  $locks = @(Invoke-EaasAzJson lock list --query '[].id' | Where-Object {
      $lockGroup = if ($_ -match '^/subscriptions/[^/]+/resourceGroups/([^/]+)/') { $Matches[1] } else { '' }
      $lockGroup -eq $rgName -or (Test-EaasAzureGroup $lockGroup $rgName) -or $_ -like "/subscriptions/$sub/providers/Microsoft.Authorization/locks/*" })
  if ($locks.Count) { throw "[Locks] Lock(s) block the destroy and only the owner can remove them: $($locks -join ', ')" }

  # 5. Phase 2 not due yet: the vault still holds soft-deleted backup items.
  $retry = ConvertTo-EaasDate $tags['EaasRetryAfter']
  if ($tags['EaasState'] -eq 'PendingVaultDeletion' -and $retry -and [datetime]::UtcNow.Date -lt $retry) {
    Write-Host "$rgName waits for its backup items to expire; run deploy_cleanup_env again on or after $(Format-Date $retry)."
    $status = "PENDING VAULT DELETION (run deploy_cleanup_env again on or after $(Format-Date $retry))"
    exit 0
  }

  # 6. Plan: what is stopped, deleted, purged and kept.
  $resources = @(Invoke-EaasAzJson resource list -g $rgName --query '[].{type:type, name:name, id:id}')
  $items = @(foreach ($vault in @($resources | Where-Object { $_['type'] -eq 'Microsoft.RecoveryServices/vaults' })) {
      foreach ($item in @(Invoke-EaasAzJson backup item list -g $rgName -v $vault['name'])) {
        [pscustomobject]@{
          Vault = $vault['name']; Name = Get-EaasField $item 'friendlyName'; Type = "$(Get-EaasField $item 'backupManagementType')/$(Get-EaasField $item 'workloadType')"
          SoftDeleted = [bool](Get-EaasField $item 'isScheduledForDeferredDelete')
        }
      }
    })
  $active = @($items | Where-Object { -not $_.SoftDeleted })
  $foreign = @($active | Where-Object { $_.Type -ne 'AzureIaasVM/VM' })
  $facts['Resources'] = "$($resources.Count) in $rgName (deleted with the group; VMs force-deleted)"
  $sections.AddRange((Format-EaasDetails "Resources in $rgName ($($resources.Count))" ($resources | ForEach-Object { "$($_['type']) $($_['name'])" })))
  $facts['Backup'] = "$($active.Count) protected item(s) to stop with their data deleted (soft-deleted 14 days), $($items.Count - $active.Count) already soft-deleted"
  $removed.Add("$rgName with its $($resources.Count) resources")
  $kept.Add('Log Analytics workspace soft-deleted for 14 days')
  if ($foreign.Count) {
    $text = "Backup items that are not Azure VMs need a manual stop first: $(($foreign | ForEach-Object { "$($_.Vault)/$($_.Name) ($($_.Type))" }) -join ', ')"
    if ($mode -eq 'destroy') { throw "[Backup] $text" }
    $warnings.Add($text)
  }
  if ($mode -eq 'plan') {
    foreach ($account in @($resources | Where-Object { $_['type'] -eq 'Microsoft.CognitiveServices/accounts' })) { $removed.Add("$($account['name']) (purged after the group is deleted)") }
    foreach ($vault in @($resources | Where-Object { $_['type'] -eq 'Microsoft.KeyVault/vaults' })) {
      $days = Invoke-EaasAz resource show --ids $vault['id'] --query properties.softDeleteRetentionInDays -o tsv
      $kept.Add("Key Vault $($vault['name']) soft-deleted for $days days (purge protection; never purged or recovered)")
    }
    if ($active.Count) { $kept.Add("$rgName with only its Recovery Services vault, if Azure keeps a vault with soft-deleted items: run deploy_cleanup_env again after 15 days") }
    $status = 'PLAN'
    exit 0
  }

  # 7. Mark the group (merge: the other tags stay).
  $null = Invoke-EaasAz tag update --resource-id $rgId --operation Merge --tags EaasState=Deleting

  # 8. Stop VM backups and delete their data; the items stay soft-deleted for 14 days.
  foreach ($item in $active) {
    Write-Host "Stopping backup of $($item.Name) in $($item.Vault) ..."
    $target = @('--container-name', $item.Name, '--item-name', $item.Name, '--vault-name', $item.Vault, '-g', $rgName)
    $null = Invoke-EaasAz backup protection disable @target --backup-management-type AzureIaasVM --workload-type VM --delete-backup-data true --yes
  }

  # 9. Delete the group (VMs force-deleted) and poll every 30 s, signing in again every 20 minutes.
  if (((Get-Date) - $lastLogin).TotalMinutes -ge 20) { Update-EaasAzLogin; $lastLogin = Get-Date }
  $null = Invoke-EaasAz group delete -n $rgName --yes --force-deletion-types Microsoft.Compute/virtualMachines --no-wait
  Write-Host "Deleting $rgName; polling every 30 s."
  $seenDeleting = $false
  $polls = 0
  do {
    if (((Get-Date) - $started).TotalMinutes -ge 165) { throw "$rgName is still being deleted after 165 minutes; the deletion continues in Azure. Run deploy_cleanup_env again later." }
    Start-Sleep -Seconds 30
    if (((Get-Date) - $lastLogin).TotalMinutes -ge 20) {
      try { Update-EaasAzLogin; $lastLogin = Get-Date } catch { Write-EaasLog warning "Re-login failed ($($_.Exception.Message)); retrying at the next poll." }
    }
    $state = Invoke-EaasAz group show -n $rgName --query properties.provisioningState -o tsv
    Write-Host ('[{0:HH:mm}] {1}' -f (Get-Date).ToUniversalTime(), ($state ?? 'deleted'))
    $polls++
    if ($state -eq 'Deleting') { $seenDeleting = $true }
  } while ($state -and ($state -eq 'Deleting' -or (-not $seenDeleting -and $polls -lt 2)))

  # 10. Outcome A: the group is gone. Outcome B: only the Recovery Services vault is left (phase 2 later). Else: fail.
  if ($state) {
    $left = @(Invoke-EaasAzJson resource list -g $rgName --query '[].{type:type, name:name}')
    if (-not $left.Count -or @($left | Where-Object { $_['type'] -ne 'Microsoft.RecoveryServices/vaults' }).Count) {
      $sections.AddRange((Format-EaasDetails "Left in $rgName ($($left.Count))" ($left | ForEach-Object { "$($_['type']) $($_['name'])" })))
      throw "$rgName was not fully deleted (state $state); the leftovers are listed in the summary. Fix the blocker, then run deploy_cleanup_env again."
    }
    $retryAfter = [datetime]::UtcNow.Date.AddDays(15).ToString('yyyy-MM-dd')
    $null = Invoke-EaasAz tag update --resource-id $rgId --operation Merge --tags EaasState=PendingVaultDeletion "EaasRetryAfter=$retryAfter"
    # Remove the group grants now, so nobody can undelete the backup items and restore the old VM disks meanwhile. A
    # removal the deploy identity's condition refuses becomes a warning with the command to run by hand.
    $notRemoved = 0
    foreach ($assignment in @(Select-EaasStaleAssignment -Assignments (Get-EaasRoleAssignment $rgId) -Scope $rgId)) {
      try { $null = Invoke-EaasAz role assignment delete --ids $assignment['id'] }
      catch {
        $notRemoved++
        $warnings.Add("Could not remove the role assignment of group $($assignment['properties']['principalId']) on ${rgName}: delete it by hand with az role assignment delete --ids $($assignment['id']). $(Get-EaasErrorHint $_.Exception.Message) $($_.Exception.Message)")
      }
    }
    $warnings.Add("Only the Recovery Services vault is left in $rgName (its backup items are soft-deleted for 14 days): run deploy_cleanup_env again on or after $retryAfter.")
    $kept.Add("$rgName with only its Recovery Services vault until $retryAfter (group role assignments removed$(if ($notRemoved) { ", except $notRemoved listed in the warnings" }))")
    $status = "PENDING VAULT DELETION (run deploy_cleanup_env again on or after $retryAfter)"
  }
  else { $status = 'DESTROYED' }
  Complete-Cleanup
  exit 0
}
catch {
  $message = $_.Exception.Message
  $status = if ($message -match '^\[([A-Za-z0-9-]+)\]') { "REFUSED: $($Matches[1])" } else { 'FAILED' }
  Write-EaasLog error $message
  $facts['Error'] = $message.Substring(0, [Math]::Min(1500, $message.Length))
  $facts['Hints'] = (Get-EaasErrorHint $message) -join ' / '
  exit 1
}
finally {
  $label = if ($status -like 'PLAN*') { 'Would remove' } elseif ($status -match '^(FAILED|REFUSED)') { 'Planned, not completed' } else { 'Removed' }
  $facts[$label] = $removed -join ' | '
  $facts['Kept'] = $kept -join ' | '
  $facts['Warnings'] = $warnings -join ' / '
  foreach ($warning in $warnings) { Write-EaasLog warning $warning }
  if ($status -ne 'VALID') {
    try { Write-EaasSummary "deploy_cleanup_env: $tier $app - $status" $facts $sections } catch { Write-EaasLog warning "Could not write the job summary: $($_.Exception.Message)" }
  }
}
