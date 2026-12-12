targetScope = 'resourceGroup'

param location string
param tags object
param appServiceIntegrationSubnetId string
param frontendLinuxFxVersion string
param apiLinuxFxVersion string

resource appServicePlan 'Microsoft.Web/serverfarms@2024-11-01' = {
  name: 'asp-contoso-university-dev-wus2'
  location: location
  kind: 'linux'
  sku: {
    name: 'B1'
    tier: 'Basic'
    size: 'B1'
    family: 'B'
    capacity: 1
  }
  properties: {
    reserved: true
  }
  tags: tags
}

resource frontendSite 'Microsoft.Web/sites@2024-11-01' = {
  name: 'app-contoso-university-web-dev-wus2'
  location: location
  kind: 'app,linux'
  properties: {
    serverFarmId: appServicePlan.id
    httpsOnly: true
    publicNetworkAccess: 'Enabled'
    virtualNetworkSubnetId: appServiceIntegrationSubnetId
    siteConfig: {
      linuxFxVersion: frontendLinuxFxVersion
      alwaysOn: true
      ftpsState: 'Disabled'
      http20Enabled: true
      healthCheckPath: '/health'
      minTlsVersion: '1.2'
    }
  }
  tags: tags
}

resource apiSite 'Microsoft.Web/sites@2024-11-01' = {
  name: 'app-contoso-university-api-dev-wus2'
  location: location
  kind: 'app,linux'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: appServicePlan.id
    httpsOnly: true
    publicNetworkAccess: 'Disabled'
    virtualNetworkSubnetId: appServiceIntegrationSubnetId
    siteConfig: {
      linuxFxVersion: apiLinuxFxVersion
      alwaysOn: true
      ftpsState: 'Disabled'
      http20Enabled: true
      healthCheckPath: '/health/live'
      minTlsVersion: '1.2'
    }
  }
  tags: tags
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
output apiSiteId string = apiSite.id
