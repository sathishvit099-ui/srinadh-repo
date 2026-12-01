// One private endpoint to one sub-resource (group ID) of a target, registered in its private DNS zones.
// Matrix row: Private Link + Private Endpoints (prod). Service modules call it when network.private is true.

import { commonType } from 'types.bicep'

@description('Values every resource module needs.')
param common commonType

@description('Name of the target resource. The endpoint is pep-<target>-<groupId>, its NIC nic-pep-<target>-<groupId>.')
param targetName string

@description('Resource ID of the target resource.')
param targetId string

@description('Private-link sub-resource of the target, for example vault, blob, sqlServer, registry.')
param groupId string

@description('Resource ID of the private endpoint subnet (snet-pe).')
param subnetId string

@description('Resource IDs of the private DNS zones the endpoint registers its A records in.')
param zoneIds string[]

var name = 'pep-${targetName}-${toLower(groupId)}'

resource endpoint 'Microsoft.Network/privateEndpoints@2026-01-01' = {
  name: name
  location: common.location
  tags: common.tags
  properties: {
    subnet: {
      id: subnetId
    }
    customNetworkInterfaceName: 'nic-${name}'
    privateLinkServiceConnections: [
      {
        name: name
        properties: {
          privateLinkServiceId: targetId
          groupIds: [
            groupId
          ]
        }
      }
    ]
  }
}

// Keeps the endpoint's A records in each zone up to date. One config per zone, named after the zone.
resource zoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2026-01-01' = if (!empty(zoneIds)) {
  parent: endpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      for zoneId in zoneIds: {
        name: replace(last(split(zoneId, '/')), '.', '-')
        properties: {
          privateDnsZoneId: zoneId
        }
      }
    ]
  }
}

output id string = endpoint.id
