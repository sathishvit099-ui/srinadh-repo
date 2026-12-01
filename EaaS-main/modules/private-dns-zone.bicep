// One private DNS zone linked to the app VNet, with optional A records.
// Used for the internal Container Apps environment's default domain in every tier (matrix row: Azure DNS).
// The zone name is known only at deployment time, so it is a module parameter.

@description('Mandatory tags.')
param tags object

@description('Zone name, for example the default domain of an internal Container Apps environment.')
param zoneName string

@description('Resource ID of the VNet the zone is linked to.')
param vnetId string

@description('A records to create, as [{ name, ip }]; for example * and @ to the environment\'s static IP.')
param aRecords array = []

resource zone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: zoneName
  location: 'global'
  tags: tags
}

resource link 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: zone
  name: 'link-${last(split(vnetId, '/'))}'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnetId
    }
  }
}

resource records 'Microsoft.Network/privateDnsZones/A@2024-06-01' = [
  for record in aRecords: {
    parent: zone
    name: record.name
    properties: {
      ttl: 300
      aRecords: [
        {
          ipv4Address: record.ip
        }
      ]
    }
  }
]

output id string = zone.id
