targetScope = 'resourceGroup'

param tags object

@description('Approved source CIDRs of private deployment runner subnets. Leave empty until runner networking is approved.')
param privateRunnerSubnetCidrs array = []

var appServiceIntegrationSubnetCidr = '10.40.0.0/26'
var privateEndpointSubnetCidr = '10.40.1.0/24'
// Endpoints share a dynamically addressed subnet. TCP 1433 supports SQL Proxy, not Redirect.
var privateEndpointPorts = [
  '443'
  '1433'
]

resource appServiceIntegrationNsg 'Microsoft.Network/networkSecurityGroups@2024-07-01' = {
  name: 'nsg-appservice-integration-contoso-university-dev-wus3'
  location: resourceGroup().location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'AllowPrivateEndpointOutbound'
        properties: {
          priority: 100
          direction: 'Outbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: appServiceIntegrationSubnetCidr
          sourcePortRange: '*'
          destinationAddressPrefix: privateEndpointSubnetCidr
          destinationPortRanges: privateEndpointPorts
        }
      }
      // VNet integration controls routed egress, not web ingress or all public egress.
      {
        name: 'DenyOtherVirtualNetworkOutbound'
        properties: {
          priority: 200
          direction: 'Outbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: appServiceIntegrationSubnetCidr
          sourcePortRange: '*'
          destinationAddressPrefix: 'VirtualNetwork'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource privateEndpointNsg 'Microsoft.Network/networkSecurityGroups@2024-07-01' = {
  name: 'nsg-private-endpoints-contoso-university-dev-wus3'
  location: resourceGroup().location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'AllowApprovedPrivateEndpointClients'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefixes: union([appServiceIntegrationSubnetCidr], privateRunnerSubnetCidrs)
          sourcePortRange: '*'
          destinationAddressPrefix: privateEndpointSubnetCidr
          destinationPortRanges: privateEndpointPorts
        }
      }
      {
        name: 'DenyOtherPrivateEndpointInbound'
        properties: {
          priority: 200
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: privateEndpointSubnetCidr
          destinationPortRange: '*'
        }
      }
      // NSGs are stateful: replies to allowed inbound connections remain permitted.
      {
        name: 'DenyPrivateEndpointLateralOutbound'
        properties: {
          priority: 200
          direction: 'Outbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: privateEndpointSubnetCidr
          sourcePortRange: '*'
          destinationAddressPrefix: 'VirtualNetwork'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource virtualNetwork 'Microsoft.Network/virtualNetworks@2024-07-01' = {
  name: 'vnet-contoso-university-dev-wus3'
  location: resourceGroup().location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.40.0.0/16'
      ]
    }
  }
}

resource appServiceIntegrationSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-07-01' = {
  parent: virtualNetwork
  name: 'snet-appservice-integration'
  properties: {
    addressPrefix: appServiceIntegrationSubnetCidr
    defaultOutboundAccess: false
    networkSecurityGroup: {
      id: appServiceIntegrationNsg.id
    }
    delegations: [
      {
        name: 'Microsoft.Web/serverFarms'
        properties: {
          serviceName: 'Microsoft.Web/serverFarms'
        }
      }
    ]
  }
}

resource privateEndpointSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-07-01' = {
  parent: virtualNetwork
  name: 'snet-private-endpoints'
  dependsOn: [
    appServiceIntegrationSubnet
  ]
  properties: {
    addressPrefix: privateEndpointSubnetCidr
    defaultOutboundAccess: false
    networkSecurityGroup: {
      id: privateEndpointNsg.id
    }
    privateEndpointNetworkPolicies: 'NetworkSecurityGroupEnabled'
  }
}

resource appServicePrivateDnsZone 'Microsoft.Network/privateDnsZones@2018-09-01' = {
  name: 'privatelink.azurewebsites.net'
  location: 'global'
  tags: tags
}

resource sqlPrivateDnsZone 'Microsoft.Network/privateDnsZones@2018-09-01' = {
  name: 'privatelink${environment().suffixes.sqlServerHostname}'
  location: 'global'
  tags: tags
}

resource keyVaultPrivateDnsZone 'Microsoft.Network/privateDnsZones@2018-09-01' = {
  name: 'privatelink.vaultcore.azure.net'
  location: 'global'
  tags: tags
}

resource appServicePrivateDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2018-09-01' = {
  parent: appServicePrivateDnsZone
  name: 'lnk-appservice-private-dev'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: virtualNetwork.id
    }
    registrationEnabled: false
  }
}

resource sqlPrivateDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2018-09-01' = {
  parent: sqlPrivateDnsZone
  name: 'lnk-sql-private-dev'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: virtualNetwork.id
    }
    registrationEnabled: false
  }
}

resource keyVaultPrivateDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2018-09-01' = {
  parent: keyVaultPrivateDnsZone
  name: 'lnk-keyvault-private-dev'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: virtualNetwork.id
    }
    registrationEnabled: false
  }
}

output appServiceIntegrationSubnetId string = appServiceIntegrationSubnet.id
output privateEndpointSubnetId string = privateEndpointSubnet.id
output appServicePrivateDnsZoneId string = appServicePrivateDnsZone.id
output sqlPrivateDnsZoneId string = sqlPrivateDnsZone.id
output keyVaultPrivateDnsZoneId string = keyVaultPrivateDnsZone.id
