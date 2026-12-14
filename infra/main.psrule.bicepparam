using 'main.bicep'

param frontendLinuxFxVersion = 'DOTNETCORE|10.0'
param apiLinuxFxVersion = 'DOTNETCORE|10.0'
param sqlEntraAdminLogin = 'Example Security Group'
param sqlEntraAdminObjectId = '00000000-0000-0000-0000-000000000001'
param sqlAlertEmailAddresses = [
  'security@example.invalid'
]
