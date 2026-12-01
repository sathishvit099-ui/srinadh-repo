// Recovery Services vault and one Enhanced backup policy for the app's VMs (vm.bicep protects them in uat and prod).
// Footer item: Azure Backup Vault.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Vault name, rsv-<app>-<env>-<id>.')
param name string

@description('Backup storage redundancy. Azure refuses a change once a VM is protected.')
param redundancy ('LocallyRedundant' | 'GeoRedundant')

@description('Days each daily recovery point is kept (Enhanced policy: at least 7).')
param dailyRetentionDays int

@description('Weeks each Sunday recovery point is kept; 0 keeps no weekly points.')
param weeklyRetentionWeeks int = 0

@description('Days the instant-restore snapshots are kept (1-30).')
param instantRestoreDays int = 2

@description('Name prefix of the resource groups Azure Backup creates for restore points, rg-<env>-<app>-rp-.')
param restorePointRgPrefix string

// Daily at 01:00 UTC; Azure reads only the time of day.
var backupTime = '2026-01-01T01:00:00Z'

resource vault 'Microsoft.RecoveryServices/vaults@2026-07-01' = {
  name: name
  location: common.location
  tags: common.tags
  sku: {
    name: 'RS0'
    tier: 'Standard'
  }
  properties: {
    // Required by this API version (the vault rejects a PUT without it). Enabled is the former default: Azure VM
    // backup is a platform operation and needs no private endpoint on the vault.
    publicNetworkAccess: 'Enabled'
    // Part of every vault PUT, so it is set before the first protected item and never reverts to the GRS default.
    redundancySettings: {
      standardTierStorageRedundancy: redundancy
      crossRegionRestore: 'Disabled'
    }
    // Soft delete keeps its enforced default (14 days). Immutability stays off and no Resource Guard is linked
    // (no multi-user authorization), so a destroy can stop protection and delete the backup data.
    securitySettings: {
      immutabilitySettings: {
        state: 'Disabled'
      }
    }
    // The complete object: this API version rejects a partial one ("monitoringSettings parameter is invalid").
    // Job failures raise Azure Monitor alerts; the classic alerts are retired and Site Recovery is not used.
    monitoringSettings: {
      azureMonitorAlertSettings: {
        alertsForAllJobFailures: 'Enabled'
        alertsForAllReplicationIssues: 'Enabled'
        alertsForAllFailoverIssues: 'Enabled'
      }
      classicAlertSettings: {
        alertsForCriticalOperations: 'Disabled'
        emailNotificationsForSiteRecovery: 'Disabled'
      }
    }
  }
}

resource vmPolicy 'Microsoft.RecoveryServices/vaults/backupPolicies@2026-08-01' = {
  parent: vault
  name: 'vm-enhanced'
  properties: {
    backupManagementType: 'AzureIaasVM'
    policyType: 'V2'
    timeZone: 'UTC'
    instantRpRetentionRangeInDays: instantRestoreDays
    instantRPDetails: {
      azureBackupRGNamePrefix: restorePointRgPrefix // Azure appends the number: rg-<env>-<app>-rp-1
    }
    schedulePolicy: {
      schedulePolicyType: 'SimpleSchedulePolicyV2'
      scheduleRunFrequency: 'Daily'
      dailySchedule: {
        scheduleRunTimes: [backupTime]
      }
    }
    retentionPolicy: {
      retentionPolicyType: 'LongTermRetentionPolicy'
      dailySchedule: {
        retentionTimes: [backupTime]
        retentionDuration: { count: dailyRetentionDays, durationType: 'Days' }
      }
      weeklySchedule: weeklyRetentionWeeks > 0
        ? {
            daysOfTheWeek: ['Sunday']
            retentionTimes: [backupTime]
            retentionDuration: { count: weeklyRetentionWeeks, durationType: 'Weeks' }
          }
        : null
    }
  }
}

// Logs only: vault metrics cannot be exported through diagnostic settings.
#disable-next-line use-recent-api-versions
resource diag 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag'
  scope: vault
  properties: {
    workspaceId: common.workspaceId
    logAnalyticsDestinationType: 'Dedicated'
    logs: [{ categoryGroup: 'allLogs', enabled: true }]
  }
}

@description('Name of the vault, for the protected items vm.bicep creates.')
output vaultName string = vault.name

@description('Resource ID of the Enhanced VM backup policy.')
output vmPolicyId string = vmPolicy.id
