targetScope = 'subscription'

@description('Azure region for the Contoso University Dev environment.')
param location string = 'westus3'

@description('Dedicated resource group for the Contoso University Dev environment.')
param resourceGroupName string = 'rg-contoso-university-dev-wus3'

@description('Runtime stack values must be supplied only after support for the selected .NET version is verified.')
param frontendLinuxFxVersion string

@description('Runtime stack values must be supplied only after support for the selected .NET version is verified.')
param apiLinuxFxVersion string

@description('Display name of the approved Entra security group that will administer the SQL server.')
param sqlEntraAdminLogin string

@description('Object ID of the approved Entra security group. Deploying this parameter grants SQL server administrator access and requires separate approval.')
param sqlEntraAdminObjectId string

@description('Approved notification recipients for SQL threat-detection alerts. Supply through protected deployment parameters.')
param sqlAlertEmailAddresses array

@description('Approved source CIDRs of private deployment runner subnets. Leave empty until runner networking is approved.')
param privateRunnerSubnetCidrs array = []

param tags object = {
  application: 'Contoso University'
  environment: 'dev'
  managedBy: 'platform-engineering'
}

resource resourceGroup 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: resourceGroupName
  location: location
  tags: tags
}

module network 'modules/network.bicep' = {
  name: 'contosoUniversityNetwork'
  scope: resourceGroup
  params: {
    tags: tags
    privateRunnerSubnetCidrs: privateRunnerSubnetCidrs
  }
}

module apps 'modules/apps.bicep' = {
  name: 'contosoUniversityApps'
  scope: resourceGroup
  params: {
    location: location
    tags: tags
    appServiceIntegrationSubnetId: network.outputs.appServiceIntegrationSubnetId
    applicationInsightsName: monitoring.outputs.applicationInsightsName
    frontendLinuxFxVersion: frontendLinuxFxVersion
    apiLinuxFxVersion: apiLinuxFxVersion
  }
}

module frontendEdge 'modules/frontend-edge.bicep' = {
  name: 'contosoUniversityFrontendEdge'
  scope: resourceGroup
  params: {
    privateLinkLocation: location
    tags: tags
    frontendSiteId: apps.outputs.frontendSiteId
    frontendSiteHostName: apps.outputs.frontendSiteHostName
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsWorkspaceId
  }
}

module data 'modules/data.bicep' = {
  name: 'contosoUniversityData'
  scope: resourceGroup
  params: {
    location: location
    tags: tags
    apiSiteId: apps.outputs.apiSiteId
    frontendSiteId: apps.outputs.frontendSiteId
    privateEndpointSubnetId: network.outputs.privateEndpointSubnetId
    sqlPrivateDnsZoneId: network.outputs.sqlPrivateDnsZoneId
    keyVaultPrivateDnsZoneId: network.outputs.keyVaultPrivateDnsZoneId
    appServicePrivateDnsZoneId: network.outputs.appServicePrivateDnsZoneId
    sqlEntraAdminLogin: sqlEntraAdminLogin
    sqlEntraAdminObjectId: sqlEntraAdminObjectId
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsWorkspaceId
    sqlAlertEmailAddresses: sqlAlertEmailAddresses
  }
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'contosoUniversityMonitoring'
  scope: resourceGroup
  params: {
    location: location
    tags: tags
  }
}

module loadTesting 'modules/load-testing.bicep' = {
  name: 'contosoUniversityLoadTesting'
  scope: resourceGroup
  params: {
    location: location
    tags: tags
  }
}

output resourceGroupId string = resourceGroup.id
output frontendSiteId string = apps.outputs.frontendSiteId
output frontendUrl string = frontendEdge.outputs.frontendUrl
output apiSiteId string = apps.outputs.apiSiteId
output sqlServerId string = data.outputs.sqlServerId
output sqlDatabaseId string = data.outputs.sqlDatabaseId
output keyVaultId string = data.outputs.keyVaultId
output logAnalyticsWorkspaceId string = monitoring.outputs.logAnalyticsWorkspaceId
