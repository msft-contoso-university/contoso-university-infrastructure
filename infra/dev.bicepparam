using 'dev.bicep'

param location = 'westus3'
param frontendLinuxFxVersion = 'DOTNETCORE|10.0'
param apiLinuxFxVersion = 'DOTNETCORE|10.0'
param sqlEntraAdminLogin = 'id-contoso-university-dev-release'
param sqlEntraAdminObjectId = readEnvironmentVariable('CONTOSO_DEV_RELEASE_PRINCIPAL_ID')
param sqlAlertEmailAddresses = []
param appServicePlanZoneRedundant = false
param sqlDatabaseZoneRedundant = false
