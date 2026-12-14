targetScope = 'resourceGroup'

param location string
param tags object
param apiSiteId string
param frontendSiteId string
param privateEndpointSubnetId string
param sqlPrivateDnsZoneId string
param keyVaultPrivateDnsZoneId string
param appServicePrivateDnsZoneId string
param sqlEntraAdminLogin string
param sqlEntraAdminObjectId string
@allowed([
  'Group'
  'Application'
])
param sqlEntraAdminPrincipalType string = 'Group'
param logAnalyticsWorkspaceId string
param sqlAlertEmailAddresses array
@allowed([
  'GP_Gen5_2'
  'P1'
])
param sqlDatabaseSkuName string = 'GP_Gen5_2'
param sqlDatabaseZoneRedundant bool = true

var usePremiumSql = sqlDatabaseSkuName == 'P1'

resource sqlServer 'Microsoft.Sql/servers@2023-08-01' = {
  name: 'sql-contosouniversity-dev-wus3'
  location: location
  properties: {
    administrators: {
      administratorType: 'ActiveDirectory'
      login: sqlEntraAdminLogin
      principalType: sqlEntraAdminPrincipalType
      sid: sqlEntraAdminObjectId
      tenantId: subscription().tenantId
      azureADOnlyAuthentication: true
    }
    publicNetworkAccess: 'Disabled'
    minimalTlsVersion: '1.2'
  }
  tags: tags
}

// Private endpoint NSGs allow SQL on TCP 1433, not the Redirect port range.
resource sqlServerConnectionPolicy 'Microsoft.Sql/servers/connectionPolicies@2023-08-01' = {
  parent: sqlServer
  name: 'Default'
  properties: {
    connectionType: 'Proxy'
  }
}

resource sqlMasterDatabase 'Microsoft.Sql/servers/databases@2023-08-01' existing = {
  parent: sqlServer
  name: 'master'
}

resource sqlMasterDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-sql-master-to-law'
  scope: sqlMasterDatabase
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      {
        category: 'SQLSecurityAuditEvents'
        enabled: true
      }
    ]
  }
}

resource sqlServerAuditingSettings 'Microsoft.Sql/servers/auditingSettings@2023-08-01' = {
  parent: sqlServer
  name: 'default'
  dependsOn: [
    sqlMasterDiagnostics
  ]
  properties: {
    state: 'Enabled'
    isAzureMonitorTargetEnabled: true
    retentionDays: 90
    auditActionsAndGroups: [
      'BATCH_COMPLETED_GROUP'
      'SUCCESSFUL_DATABASE_AUTHENTICATION_GROUP'
      'FAILED_DATABASE_AUTHENTICATION_GROUP'
    ]
  }
}

resource sqlServerSecurityAlertPolicy 'Microsoft.Sql/servers/securityAlertPolicies@2023-08-01' = {
  parent: sqlServer
  name: 'Default'
  properties: {
    state: 'Enabled'
    disabledAlerts: []
    emailAccountAdmins: true
    emailAddresses: sqlAlertEmailAddresses
  }
}

// Express VA uses Microsoft-managed storage and requires Defender for Azure SQL
// to be enabled on the subscription before deployment.
resource sqlServerVulnerabilityAssessment 'Microsoft.Sql/servers/sqlVulnerabilityAssessments@2023-08-01' = {
  parent: sqlServer
  name: 'default'
  dependsOn: [
    sqlServerSecurityAlertPolicy
  ]
  properties: {
    state: 'Enabled'
  }
}

resource sqlDatabase 'Microsoft.Sql/servers/databases@2023-08-01' = {
  parent: sqlServer
  name: 'sqldb-university-dev'
  location: location
  sku: {
    name: sqlDatabaseSkuName
    tier: usePremiumSql ? 'Premium' : 'GeneralPurpose'
    family: usePremiumSql ? null : 'Gen5'
    capacity: usePremiumSql ? 125 : 2
  }
  properties: {
    maxSizeBytes: 2147483648
    zoneRedundant: sqlDatabaseZoneRedundant
  }
  tags: tags
}

resource sqlDatabaseAuditingSettings 'Microsoft.Sql/servers/databases/auditingSettings@2023-08-01' = {
  parent: sqlDatabase
  name: 'default'
  dependsOn: [
    sqlDiagnostics
  ]
  properties: {
    state: 'Enabled'
    isAzureMonitorTargetEnabled: true
    retentionDays: 90
    auditActionsAndGroups: [
      'DATABASE_OBJECT_CHANGE_GROUP'
      'DATABASE_PRINCIPAL_CHANGE_GROUP'
      'DATABASE_ROLE_MEMBER_CHANGE_GROUP'
    ]
  }
}

resource sqlDatabaseSecurityAlertPolicy 'Microsoft.Sql/servers/databases/securityAlertPolicies@2023-08-01' = {
  parent: sqlDatabase
  name: 'Default'
  properties: {
    state: 'Enabled'
    disabledAlerts: []
    emailAccountAdmins: true
    emailAddresses: sqlAlertEmailAddresses
  }
}

resource keyVault 'Microsoft.KeyVault/vaults@2024-11-01' = {
  name: 'kv-contosouni-dev-wus3'
  location: location
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    enablePurgeProtection: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      bypass: 'None'
      defaultAction: 'Deny'
    }
  }
  tags: tags
}

resource sqlDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-sql-database-to-law'
  scope: sqlDatabase
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      {
        category: 'QueryStoreRuntimeStatistics'
        enabled: true
      }
      {
        category: 'SQLSecurityAuditEvents'
        enabled: true
      }
      {
        category: 'Timeouts'
        enabled: true
      }
      {
        category: 'DatabaseWaitStatistics'
        enabled: true
      }
    ]
  }
}

resource keyVaultDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'diag-keyvault-to-law'
  scope: keyVault
  properties: {
    workspaceId: logAnalyticsWorkspaceId
    logs: [
      {
        category: 'AuditEvent'
        enabled: true
      }
    ]
  }
}

var privateAppSites = [
  {
    name: 'api'
    id: apiSiteId
  }
  {
    name: 'frontend'
    id: frontendSiteId
  }
]

resource appPrivateEndpoints 'Microsoft.Network/privateEndpoints@2024-07-01' = [for site in privateAppSites: {
  name: 'pep-contoso-university-${site.name}'
  location: location
  properties: {
    subnet: {
      id: privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: '${site.name}-site'
        properties: {
          privateLinkServiceId: site.id
          groupIds: [
            'sites'
          ]
        }
      }
    ]
  }
  tags: tags
}]

resource appPrivateDnsZoneGroups 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-07-01' = [for i in range(0, length(privateAppSites)): {
  parent: appPrivateEndpoints[i]
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'appservice'
        properties: {
          privateDnsZoneId: appServicePrivateDnsZoneId
        }
      }
    ]
  }
}]

resource sqlPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-07-01' = {
  name: 'pep-contoso-university-sql'
  location: location
  properties: {
    subnet: {
      id: privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'sql-server'
        properties: {
          privateLinkServiceId: sqlServer.id
          groupIds: [
            'sqlServer'
          ]
        }
      }
    ]
  }
  tags: tags
}

resource sqlPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-07-01' = {
  parent: sqlPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'sql'
        properties: {
          privateDnsZoneId: sqlPrivateDnsZoneId
        }
      }
    ]
  }
}

resource keyVaultPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-07-01' = {
  name: 'pep-contoso-university-kv'
  location: location
  properties: {
    subnet: {
      id: privateEndpointSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'key-vault'
        properties: {
          privateLinkServiceId: keyVault.id
          groupIds: [
            'vault'
          ]
        }
      }
    ]
  }
  tags: tags
}

resource keyVaultPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-07-01' = {
  parent: keyVaultPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'key-vault'
        properties: {
          privateDnsZoneId: keyVaultPrivateDnsZoneId
        }
      }
    ]
  }
}

output sqlServerId string = sqlServer.id
output sqlServerName string = sqlServer.name
output sqlDatabaseId string = sqlDatabase.id
output sqlDatabaseName string = sqlDatabase.name
output keyVaultId string = keyVault.id
output keyVaultName string = keyVault.name
