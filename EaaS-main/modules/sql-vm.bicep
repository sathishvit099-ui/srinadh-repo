// SQL IaaS Agent registration of the SQL VM: pay-as-you-go licence, full management, data/log/tempdb on their own disks.
// Matrix row: SQL - VM (vm.bicep with role sql creates the VM and its data disks at LUN 0, 1 and 2).

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Name of the SQL VM in this resource group; the registration has the same name.')
param vmName string

@description('SQL Server edition of the image: Developer (sqldev-gen2) or Standard (standard-gen2).')
param sqlImageSku ('Developer' | 'Standard')

resource vm 'Microsoft.Compute/virtualMachines@2026-03-01' existing = {
  name: vmName
}

resource sqlVm 'Microsoft.SqlVirtualMachine/sqlVirtualMachines@2023-10-01' = {
  name: vmName
  location: common.location
  tags: common.tags
  properties: {
    virtualMachineResourceId: vm.id
    sqlServerLicenseType: 'PAYG'
    sqlImageSku: sqlImageSku
    sqlManagement: 'Full'
    leastPrivilegeMode: 'Enabled'
    enableAutomaticUpgrade: true
    // SQL Server listens on 1433 for the virtual network only. No SQL logins are created.
    serverConfigurationsManagementSettings: {
      sqlConnectivityUpdateSettings: { connectivityType: 'PRIVATE', port: 1433 }
    }
    // Data, log and tempdb on the empty disks at LUN 0, 1 and 2. E2s_v5 has no local temporary disk, so tempdb gets a disk too.
    // This automated storage configuration requires Premium SSD disks, so every tier gives the SQL VM Premium_LRS.
    storageConfigurationSettings: {
      diskConfigurationType: 'NEW'
      storageWorkloadType: 'GENERAL'
      sqlDataSettings: { luns: [0], defaultFilePath: 'F:\\SQLData' }
      sqlLogSettings: { luns: [1], defaultFilePath: 'G:\\SQLLog' }
      sqlTempDbSettings: { luns: [2], defaultFilePath: 'H:\\SQLTemp' }
    }
  }
}

@description('Resource ID of the SQL virtual machine registration.')
output id string = sqlVm.id
