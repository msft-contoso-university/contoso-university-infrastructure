targetScope = 'resourceGroup'

param location string = resourceGroup().location
param frontendLinuxFxVersion string
param apiLinuxFxVersion string
param sqlEntraAdminLogin string
param sqlEntraAdminObjectId string
param sqlAlertEmailAddresses array
param appServicePlanZoneRedundant bool = true
param sqlDatabaseZoneRedundant bool = true
param tags object = {
  application: 'Contoso University'
  environment: 'dev'
  managedBy: 'platform-engineering'
}

// Keep this independent of nested outputs so ARM can check quota before apply.
resource appServicePlan 'Microsoft.Web/serverfarms@2024-11-01' = {
  name: 'asp-contoso-university-dev-wus3'
  location: location
  kind: 'linux'
  sku: {
    name: 'P1v3'
    tier: 'PremiumV3'
    size: 'P1v3'
    family: 'P'
    capacity: 2
  }
  properties: {
    reserved: true
    zoneRedundant: appServicePlanZoneRedundant
  }
  tags: tags
}

module network 'modules/network.bicep' = {
  name: 'contosoUniversityNetwork'
  params: {
    tags: tags
    privateRunnerSubnetCidrs: []
  }
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'contosoUniversityMonitoring'
  params: {
    location: location
    tags: tags
  }
}

module apps 'modules/apps.bicep' = {
  name: 'contosoUniversityApps'
  params: {
    location: location
    tags: tags
    existingAppServicePlanId: appServicePlan.id
    appServiceIntegrationSubnetId: network.outputs.appServiceIntegrationSubnetId
    applicationInsightsName: monitoring.outputs.applicationInsightsName
    frontendLinuxFxVersion: frontendLinuxFxVersion
    apiLinuxFxVersion: apiLinuxFxVersion
    assignTelemetryRoles: false
  }
}

module frontendEdge 'modules/frontend-edge.bicep' = {
  name: 'contosoUniversityFrontendEdge'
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
    sqlEntraAdminPrincipalType: 'Application'
    logAnalyticsWorkspaceId: monitoring.outputs.logAnalyticsWorkspaceId
    sqlAlertEmailAddresses: sqlAlertEmailAddresses
    sqlDatabaseSkuName: 'P1'
    sqlDatabaseZoneRedundant: sqlDatabaseZoneRedundant
  }
}

module loadTesting 'modules/load-testing.bicep' = {
  name: 'contosoUniversityLoadTesting'
  params: {
    location: location
    tags: tags
  }
}

output frontendSiteId string = apps.outputs.frontendSiteId
output apiSiteId string = apps.outputs.apiSiteId
output apiSqlClientId string = apps.outputs.apiSqlClientId
output apiSqlPrincipalId string = apps.outputs.apiSqlPrincipalId
output frontendUrl string = frontendEdge.outputs.frontendUrl
output sqlServerId string = data.outputs.sqlServerId
output sqlDatabaseId string = data.outputs.sqlDatabaseId
output applicationInsightsName string = monitoring.outputs.applicationInsightsName
output logAnalyticsWorkspaceId string = monitoring.outputs.logAnalyticsWorkspaceId
