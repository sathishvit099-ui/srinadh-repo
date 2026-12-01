// The 18 privatelink DNS zones the prod private endpoints register in, each linked to the app VNet.
// Matrix row: Azure DNS (prod). A name without a record falls back to public DNS (NxDomainRedirect).

@description('Mandatory tags.')
param tags object

@description('Resource ID of the app VNet the zones are linked to.')
param vnetId string

// Zone name by output key. The storage and SQL hosts differ per Azure cloud, so they come from environment()
// (a hard-coded cloud host is a linter error).
var zoneNames = {
  vault: 'privatelink.vaultcore.azure.net'
  blob: 'privatelink.blob.${environment().suffixes.storage}'
  queue: 'privatelink.queue.${environment().suffixes.storage}'
  table: 'privatelink.table.${environment().suffixes.storage}'
  dfs: 'privatelink.dfs.${environment().suffixes.storage}'
  sites: 'privatelink.azurewebsites.net'
  sqlServer: 'privatelink${environment().suffixes.sqlServerHostname}'
  postgresqlServer: 'privatelink.postgres.database.azure.com'
  cosmos: 'privatelink.documents.azure.com'
  redis: 'privatelink.redis.azure.net'
  registry: 'privatelink.azurecr.io'
  servicebus: 'privatelink.servicebus.windows.net'
  eventgrid: 'privatelink.eventgrid.azure.net'
  openai: 'privatelink.openai.azure.com'
  cognitiveservices: 'privatelink.cognitiveservices.azure.com'
  servicesai: 'privatelink.services.ai.azure.com'
  datafactory: 'privatelink.datafactory.azure.net'
  adfportal: 'privatelink.adf.azure.com'
}

resource zones 'Microsoft.Network/privateDnsZones@2024-06-01' = [
  for zone in items(zoneNames): {
    name: zone.value
    location: 'global'
    tags: tags
  }
]

// NxDomainRedirect: resources with private endpoints in other networks (other apps) still resolve publicly.
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [
  for (zone, i) in items(zoneNames): {
    parent: zones[i]
    name: 'link-${last(split(vnetId, '/'))}'
    location: 'global'
    tags: tags
    properties: {
      registrationEnabled: false
      resolutionPolicy: 'NxDomainRedirect'
      virtualNetwork: { id: vnetId }
    }
  }
]

@description('Zone resource IDs by key (networkType.dnsZoneIds): vault, blob, queue, table, dfs, sites, sqlServer, postgresqlServer, cosmos, redis, registry, servicebus, eventgrid, openai, cognitiveservices, servicesai, datafactory, adfportal.')
output zoneIds object = {
  vault: resourceId('Microsoft.Network/privateDnsZones', zoneNames.vault)
  blob: resourceId('Microsoft.Network/privateDnsZones', zoneNames.blob)
  queue: resourceId('Microsoft.Network/privateDnsZones', zoneNames.queue)
  table: resourceId('Microsoft.Network/privateDnsZones', zoneNames.table)
  dfs: resourceId('Microsoft.Network/privateDnsZones', zoneNames.dfs)
  sites: resourceId('Microsoft.Network/privateDnsZones', zoneNames.sites)
  sqlServer: resourceId('Microsoft.Network/privateDnsZones', zoneNames.sqlServer)
  postgresqlServer: resourceId('Microsoft.Network/privateDnsZones', zoneNames.postgresqlServer)
  cosmos: resourceId('Microsoft.Network/privateDnsZones', zoneNames.cosmos)
  redis: resourceId('Microsoft.Network/privateDnsZones', zoneNames.redis)
  registry: resourceId('Microsoft.Network/privateDnsZones', zoneNames.registry)
  servicebus: resourceId('Microsoft.Network/privateDnsZones', zoneNames.servicebus)
  eventgrid: resourceId('Microsoft.Network/privateDnsZones', zoneNames.eventgrid)
  openai: resourceId('Microsoft.Network/privateDnsZones', zoneNames.openai)
  cognitiveservices: resourceId('Microsoft.Network/privateDnsZones', zoneNames.cognitiveservices)
  servicesai: resourceId('Microsoft.Network/privateDnsZones', zoneNames.servicesai)
  datafactory: resourceId('Microsoft.Network/privateDnsZones', zoneNames.datafactory)
  adfportal: resourceId('Microsoft.Network/privateDnsZones', zoneNames.adfportal)
}
