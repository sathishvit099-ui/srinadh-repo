// PSRule input for environments/uat.bicep: placeholder values only. The secure parameters stay empty (no secrets).
using '../environments/uat.bicep'

param appName = 'psrulename'
param owner = 'platform-team'
param costCenter = 'cc-0000'
param instanceId = '0a1b'
param addressPrefix = '10.48.0.0/20'
param location = 'eastus'

// Placeholder object IDs, not real principals. Both tier groups are set so that PSRule sees the role assignments.
param dbAdmin = {
  objectId: '00000000-0000-0000-0000-000000000001'
  name: 'eaas-db-admins'
  principalType: 'Group'
}
param tierAdminGroupId = '00000000-0000-0000-0000-000000000002'
param tierReaderGroupId = '00000000-0000-0000-0000-000000000003'

// Documentation addresses (RFC 5737), 6 in all: Azure.SQL.FirewallIPRange allows at most 10.
param allowedIpRanges = ['203.0.113.10', '203.0.113.20/32', '198.51.100.0/30']

param existing = {
  logicApp: false
  databricksNsg: false
  appGwNsg: false
  postgresStorageGb: 0
}

// Well-formed but unusable: the modulus is a pattern, so no private key exists for it.
param vmLnxSshPublicKey = 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB psrule-placeholder'
