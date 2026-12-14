using 'dev.bicep'

param location = 'westus3'
param frontendLinuxFxVersion = 'DOTNETCORE|10.0'
param apiLinuxFxVersion = 'DOTNETCORE|10.0'
param sqlEntraAdminLogin = 'Example Release Identity'
param sqlEntraAdminObjectId = '00000000-0000-0000-0000-000000000001'
param appServicePlanZoneRedundant = false
param sqlAlertEmailAddresses = [
  'security@example.invalid'
]
