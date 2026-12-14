targetScope = 'resourceGroup'

param location string
param tags object
param appServiceIntegrationSubnetId string
param frontendLinuxFxVersion string
param apiLinuxFxVersion string
param applicationInsightsName string
param existingAppServicePlanId string = ''
@description('Keep false for the RG Contributor release identity; a separately authorized bootstrap grants the two resource-scoped telemetry roles.')
param assignTelemetryRoles bool = true

resource applicationInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: applicationInsightsName
}

var monitoringMetricsPublisherRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '3913510d-42f4-4e42-8a64-420c390055eb')
var telemetrySettings = [
  {
    name: 'ApplicationInsightsAgent_EXTENSION_VERSION'
    value: '~3'
  }
  {
    name: 'XDT_MicrosoftApplicationInsights_Mode'
    value: 'recommended'
  }
  {
    name: 'XDT_MicrosoftApplicationInsights_PreemptSdk'
    value: '1'
  }
  {
    name: 'APPINSIGHTS_JAVASCRIPT_ENABLED'
    value: 'false'
  }
]

resource appServicePlan 'Microsoft.Web/serverfarms@2024-11-01' = if (empty(existingAppServicePlanId)) {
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
    zoneRedundant: true
  }
  tags: tags
}

var serverFarmId = empty(existingAppServicePlanId) ? appServicePlan!.id : existingAppServicePlanId

resource apiSqlIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: 'id-contoso-university-api-dev'
  location: location
  tags: tags
}

resource frontendSite 'Microsoft.Web/sites@2024-11-01' = {
  name: 'app-contoso-university-web-dev-wus3'
  location: location
  kind: 'app,linux'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: serverFarmId
    httpsOnly: true
    publicNetworkAccess: 'Disabled'
    clientCertEnabled: true
    clientCertMode: 'OptionalInteractiveUser'
    virtualNetworkSubnetId: appServiceIntegrationSubnetId
    siteConfig: {
      linuxFxVersion: frontendLinuxFxVersion
      appSettings: concat(telemetrySettings, [
        {
          name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING'
          value: 'Authorization=AAD'
        }
        {
          name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
          value: applicationInsights.properties.ConnectionString
        }
      ])
      alwaysOn: true
      ftpsState: 'Disabled'
      http20Enabled: true
      healthCheckPath: '/health'
      minTlsVersion: '1.2'
      numberOfWorkers: 2
    }
  }
  tags: tags
}

resource apiSite 'Microsoft.Web/sites@2024-11-01' = {
  name: 'app-contoso-university-api-dev-wus3'
  location: location
  kind: 'app,linux'
  identity: {
    type: 'SystemAssigned, UserAssigned'
    userAssignedIdentities: {
      '${apiSqlIdentity.id}': {}
    }
  }
  properties: {
    serverFarmId: serverFarmId
    httpsOnly: true
    publicNetworkAccess: 'Disabled'
    clientCertEnabled: true
    clientCertMode: 'OptionalInteractiveUser'
    virtualNetworkSubnetId: appServiceIntegrationSubnetId
    siteConfig: {
      linuxFxVersion: apiLinuxFxVersion
      appSettings: concat(telemetrySettings, [
        {
          name: 'AZURE_CLIENT_ID'
          value: apiSqlIdentity.properties.clientId
        }
        {
          name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING'
          value: 'Authorization=AAD;ClientId=${apiSqlIdentity.properties.clientId}'
        }
        {
          name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
          value: applicationInsights.properties.ConnectionString
        }
      ])
      alwaysOn: true
      ftpsState: 'Disabled'
      http20Enabled: true
      healthCheckPath: '/health/live'
      minTlsVersion: '1.2'
      numberOfWorkers: 2
    }
  }
  tags: tags
}

resource frontendTelemetryPublisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (assignTelemetryRoles) {
  scope: applicationInsights
  name: guid(applicationInsights.id, frontendSite.id, monitoringMetricsPublisherRoleId)
  properties: {
    roleDefinitionId: monitoringMetricsPublisherRoleId
    principalId: frontendSite.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource apiTelemetryPublisher 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (assignTelemetryRoles) {
  scope: applicationInsights
  name: guid(applicationInsights.id, apiSite.id, monitoringMetricsPublisherRoleId)
  properties: {
    roleDefinitionId: monitoringMetricsPublisherRoleId
    principalId: apiSqlIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource frontendFtpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-11-01' = {
  parent: frontendSite
  name: 'ftp'
  properties: {
    allow: false
  }
}

resource frontendScmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-11-01' = {
  parent: frontendSite
  name: 'scm'
  properties: {
    allow: false
  }
}

resource apiFtpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-11-01' = {
  parent: apiSite
  name: 'ftp'
  properties: {
    allow: false
  }
}

resource apiScmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-11-01' = {
  parent: apiSite
  name: 'scm'
  properties: {
    allow: false
  }
}

output frontendSiteId string = frontendSite.id
output frontendSiteHostName string = frontendSite.properties.defaultHostName
output apiSiteId string = apiSite.id
output apiSqlClientId string = apiSqlIdentity.properties.clientId
output apiSqlPrincipalId string = apiSqlIdentity.properties.principalId
