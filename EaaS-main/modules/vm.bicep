// One Windows, SQL Server or Linux VM: NIC without public IP, Trusted Launch, agents, DCR link, shutdown, backup, break-glass secret.
// Matrix rows: VM - Windows, VM - Linux, SQL - VM (the VM itself; sql-vm.bicep registers SQL Server).

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('VM name, for example vm-win-<app>-<env>. The NIC is nic-<name>, the disks osdisk-<name> and disk-<name>-lun<n>.')
param name string

@description('Guest host name (at most 15 characters on Windows).')
param computerName string

@description('win: Windows Server; sql: SQL Server on Windows Server; lnx: Linux with SSH keys only.')
param role ('win' | 'sql' | 'lnx')

@description('VM size, for example Standard_D2s_v5. It must support Trusted Launch, encryption at host and accelerated networking.')
param size string

@description('Storage type of the OS disk and the data disks, for example Premium_LRS.')
param osDiskSku string

@description('Marketplace image { publisher, offer, sku, version }; a Gen2 image (Trusted Launch).')
param image object

@description('Empty data disks [{ lun, sizeGb, caching }]. The SQL VM uses LUN 0 data, 1 log, 2 tempdb (sql-vm.bicep).')
param dataDisks array = []

@description('Resource ID of the VM subnet (snet-vm).')
param subnetId string

@description('Local administrator name. Break-glass only: people sign in with Entra ID.')
param adminUsername string

@description('win/sql: the new local admin password, only when the VM is created. Empty: the VM exists and gets no password.')
@secure()
param adminPassword string = ''

@description('lnx: the new SSH private key, only when the VM is created. It is only stored in the Key Vault.')
@secure()
param sshPrivateKey string = ''

@description('lnx: the SSH public key (ssh-rsa), on every run the stored or the new one.')
param sshPublicKey string = ''

@description('lnx: name of the Microsoft.Compute/sshPublicKeys resource that keeps the public key.')
param sshKeyName string = ''

@description('Name of the app Key Vault in this resource group; it receives the break-glass secret.')
param keyVaultName string

@description('Name of the break-glass secret, for example vm-win-admin-password or vm-lnx-ssh-private-key.')
param secretName string

@description('Resource ID of the VM data collection rule (monitoring.bicep).')
param dcrId string

@description('Resource ID of a load balancer backend pool for the NIC. Empty: none.')
param loadBalancerPoolId string = ''

@description('Daily shutdown time HHmm in UTC, for example 1900. Empty: no shutdown.')
param autoShutdownTime string = ''

@description('Recovery Services vault in this resource group that protects the VM (with backupPolicyId).')
param backupVaultName string = ''

@description('Resource ID of the VM backup policy. Empty: the VM is not protected.')
param backupPolicyId string = ''

@description('Create the VM availability alert alert-vmavail-<name>.')
param availabilityAlert bool = false

var isLinux = role == 'lnx'
var os = isLinux ? 'Linux' : 'Windows'

// The break-glass credential: the admin password on Windows, the SSH private key on Linux.
var secretValue = isLinux ? sshPrivateKey : adminPassword

// SQL Server images are not on the image list of Azure-orchestrated patching, so Windows Update patches them.
var windowsPatchMode = role == 'sql' ? 'AutomaticByOS' : 'AutomaticByPlatform'
var rebootIfRequired = { rebootSetting: 'IfRequired' }

// Boot integrity attestation, Entra ID sign-in (with the Virtual Machine Administrator Login role), Azure Monitor Agent.
var agentList = [
  { type: 'GuestAttestation', publisher: 'Microsoft.Azure.Security.${os}Attestation', autoUpgrade: true }
  { type: isLinux ? 'AADSSHLoginForLinux' : 'AADLoginForWindows', publisher: 'Microsoft.Azure.ActiveDirectory', autoUpgrade: false }
  { type: 'AzureMonitor${os}Agent', publisher: 'Microsoft.Azure.Monitor', autoUpgrade: true }
]

// ARM validates the names of skipped resources too, so unused optional names get a placeholder.
var sshKeyResourceName = empty(sshKeyName) ? 'none' : sshKeyName
var backupContainer = 'iaasvmcontainer;iaasvmcontainerv2;${resourceGroup().name};${name}'
var backupItemName = '${empty(backupVaultName) ? 'none' : backupVaultName}/Azure/${backupContainer}/vm;iaasvmcontainerv2;${resourceGroup().name};${name}'

resource vault 'Microsoft.KeyVault/vaults@2026-02-01' existing = {
  name: keyVaultName
}

// Written once, before the VM: the deploy script sends a credential only for a VM that does not exist yet.
resource secret 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (!empty(secretValue)) {
  parent: vault
  name: secretName
  tags: { vm: name, user: adminUsername }
  properties: { value: secretValue, contentType: 'text/plain' }
}

resource sshKey 'Microsoft.Compute/sshPublicKeys@2026-03-01' = if (isLinux) {
  name: sshKeyResourceName
  location: common.location
  tags: common.tags
  properties: { publicKey: sshPublicKey }
}

resource nic 'Microsoft.Network/networkInterfaces@2025-07-01' = {
  name: 'nic-${name}'
  location: common.location
  tags: common.tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: subnetId }
          loadBalancerBackendAddressPools: empty(loadBalancerPoolId) ? [] : [{ id: loadBalancerPoolId }]
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2026-03-01' = {
  name: name
  location: common.location
  tags: union(common.tags, { EaasVm: role })
  identity: { type: 'SystemAssigned' }
  properties: {
    hardwareProfile: { vmSize: size }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
      encryptionAtHost: true
    }
    storageProfile: {
      imageReference: image
      osDisk: {
        name: 'osdisk-${name}'
        createOption: 'FromImage'
        caching: 'ReadWrite'
        deleteOption: 'Delete'
        managedDisk: { storageAccountType: osDiskSku }
      }
      dataDisks: [
        for disk in dataDisks: {
          lun: disk.lun
          name: 'disk-${name}-lun${disk.lun}'
          createOption: 'Empty'
          diskSizeGB: disk.sizeGb
          caching: disk.caching
          deleteOption: 'Delete'
          managedDisk: { storageAccountType: osDiskSku }
        }
      ]
    }
    osProfile: {
      computerName: computerName
      adminUsername: adminUsername
      // Sent only with a new VM; an existing VM is never sent a password again.
      adminPassword: empty(adminPassword) ? null : adminPassword
      windowsConfiguration: isLinux
        ? null
        : {
            enableAutomaticUpdates: true
            patchSettings: {
              patchMode: windowsPatchMode
              assessmentMode: 'AutomaticByPlatform'
              automaticByPlatformSettings: role == 'win' ? rebootIfRequired : null
            }
          }
      linuxConfiguration: isLinux
        ? {
            disablePasswordAuthentication: true
            ssh: { publicKeys: [{ path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey }] }
            patchSettings: {
              patchMode: 'AutomaticByPlatform'
              assessmentMode: 'AutomaticByPlatform'
              automaticByPlatformSettings: rebootIfRequired
            }
          }
        : null
    }
    networkProfile: {
      networkInterfaces: [{ id: nic.id, properties: { deleteOption: 'Delete' } }]
    }
    diagnosticsProfile: {
      bootDiagnostics: { enabled: true }
    }
  }
  // No VM exists with a credential that is not stored, and no Linux VM without its key resource.
  dependsOn: [secret, sshKey]
}

// Installed in this order, one at a time (batch size 1): the Compute provider rejects parallel extension operations.
@batchSize(1)
resource agents 'Microsoft.Compute/virtualMachines/extensions@2026-03-01' = [
  for agent in agentList: {
    parent: vm
    name: agent.type
    location: common.location
    properties: {
      publisher: agent.publisher
      type: agent.type
      typeHandlerVersion: '1.0'
      autoUpgradeMinorVersion: true
      enableAutomaticUpgrade: agent.autoUpgrade
    }
  }
]

// Guest data reaches Log Analytics through the agent. The VM has no diagnostic setting:
// Azure Backup cannot restore a VM that has one as a new VM.
resource dcrLink 'Microsoft.Insights/dataCollectionRuleAssociations@2024-03-11' = {
  name: last(split(dcrId, '/'))
  scope: vm
  properties: { dataCollectionRuleId: dcrId }
  dependsOn: [agents]
}

resource shutdown 'Microsoft.DevTestLab/schedules@2018-09-15' = if (!empty(autoShutdownTime)) {
  name: 'shutdown-computevm-${name}'
  location: common.location
  tags: common.tags
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: { time: autoShutdownTime }
    timeZoneId: 'UTC'
    targetResourceId: vm.id
  }
}

resource backupItem 'Microsoft.RecoveryServices/vaults/backupFabrics/protectionContainers/protectedItems@2026-08-01' = if (!empty(backupPolicyId)) {
  name: backupItemName
  properties: {
    protectedItemType: 'Microsoft.Compute/virtualMachines'
    policyId: backupPolicyId
    sourceResourceId: vm.id
  }
}

// No actions: the alert processing rule of the resource group adds the action group.
resource availability 'Microsoft.Insights/metricAlerts@2026-01-01' = if (availabilityAlert) {
  name: 'alert-vmavail-${name}'
  location: 'global'
  tags: common.tags
  properties: {
    description: 'VM availability below 1 over 15 minutes.'
    severity: 1
    enabled: true
    scopes: [vm.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'VmAvailability'
          metricNamespace: 'Microsoft.Compute/virtualMachines'
          metricName: 'VmAvailabilityMetric'
          operator: 'LessThan'
          threshold: 1
          timeAggregation: 'Average'
        }
      ]
    }
  }
}

@description('Resource ID of the VM.')
output id string = vm.id

@description('Name of the VM.')
output name string = vm.name

@description('Object ID of the VM system-assigned identity.')
output principalId string = vm.?identity.?principalId ?? ''

@description('Private IP address of the NIC.')
output privateIp string = nic.properties.ipConfigurations[0].properties.privateIPAddress
