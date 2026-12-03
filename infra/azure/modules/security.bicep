param location string
param prefix string
param suffix string
param tags object
param peSubnetId string
param kvZoneId string
param workspaceId string
param kvPurgeProtection bool = true

@secure()
param jwtSecret string
@secure()
param pgAdminPassword string
@secure()
param servicePasswords object

// One user-assigned identity shared by all container apps and the db-init job.
resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${prefix}-apps'
  location: location
  tags: tags
}

resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'kv-${prefix}-${suffix}'
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 90
    // true is the secure setting but cannot be undone, and a purge-protected vault name stays reserved for 90 days after delete.
    enablePurgeProtection: kvPurgeProtection ? true : null
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
  }
}

var dbKeys = [
  'identity'
  'inventory'
  'sales'
  'master_data'
  'reporting'
  'procurement'
  'finance'
]

resource secretJwt 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: kv
  name: 'jwt-secret'
  properties: {
    value: jwtSecret
  }
}

resource secretPgAdmin 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: kv
  name: 'pg-admin-password'
  properties: {
    value: pgAdminPassword
  }
}

// Key Vault secret names allow letters, digits and hyphens only, so master_data becomes master-data.
resource secretsDb 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = [for k in dbKeys: {
  parent: kv
  name: 'db-password-${replace(k, '_', '-')}'
  properties: {
    value: servicePasswords[k]
  }
}]

// Key Vault Secrets User for the shared identity
resource kvSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, uami.id, '4633458b-17de-408a-b874-0445c86b69e6')
  scope: kv
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource kvPe 'Microsoft.Network/privateEndpoints@2023-11-01' = {
  name: 'pe-kv-${prefix}'
  location: location
  tags: tags
  properties: {
    subnet: {
      id: peSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'keyvault'
        properties: {
          privateLinkServiceId: kv.id
          groupIds: [
            'vault'
          ]
        }
      }
    ]
  }
}

resource kvPeDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-11-01' = {
  parent: kvPe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'vault'
        properties: {
          privateDnsZoneId: kvZoneId
        }
      }
    ]
  }
}

resource kvDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'to-log-analytics'
  scope: kv
  properties: {
    workspaceId: workspaceId
    logs: [
      {
        categoryGroup: 'audit'
        enabled: true
      }
    ]
    metrics: [
      {
        category: 'AllMetrics'
        enabled: true
      }
    ]
  }
}

output identityId string = uami.id
output identityPrincipalId string = uami.properties.principalId
output kvName string = kv.name
output kvUri string = kv.properties.vaultUri
