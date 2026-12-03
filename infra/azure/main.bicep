// =====================================================================
// NovaCorp ERP - Azure platform (resource-group scope)
//
// Phase 1 (deployApps = false): network, security, registry, data, monitoring,
//                               Container Apps environment, Redis, Kafka, db-init job
// Phase 2 (deployApps = true) : also deploys the 9 ERP container apps
//                               (images must already be in the registry)
// Optional                    : enableFrontDoor adds Front Door Premium + WAF
//
// See docs/DEPLOYMENT.md. Run scripts/deploy-azure.ps1 instead of calling this by hand.
// =====================================================================
targetScope = 'resourceGroup'

@description('Short lowercase prefix used in resource names.')
@minLength(3)
@maxLength(12)
param prefix string = 'novacorp'

param location string = resourceGroup().location

@description('false = platform only. true = also deploy the 9 ERP container apps.')
param deployApps bool = false

@description('Tag of the ERP images already pushed to the registry.')
param imageTag string = 'latest'

@description('Adds Azure Front Door Premium + WAF in front of the frontend and gateway (needs deployApps = true).')
param enableFrontDoor bool = false

@description('Public base URL used for the frontend API_BASE_URL and gateway CORS. Set it to the Front Door URL once that exists.')
param publicBaseUrlOverride string = ''

@description('PostgreSQL compute. Burstable for dev, GeneralPurpose for prod.')
param pgSkuName string = 'Standard_B1ms'
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param pgTier string = 'Burstable'
param pgStorageGb int = 32
@description('Zone-redundant HA. Requires GeneralPurpose or MemoryOptimized and a region with zones.')
param pgHighAvailability bool = false
param pgGeoRedundantBackup bool = false
param pgAdminLogin string = 'pgadmin'

@description('Container Apps environment spread across zones (needs a region with availability zones).')
param zoneRedundant bool = false

@description('Premium adds geo-replication; Standard is enough to start.')
@allowed([ 'Basic', 'Standard', 'Premium' ])
param acrSku string = 'Standard'

param logRetentionDays int = 30

@description('Key Vault purge protection. Secure for prod, but the vault name stays reserved for 90 days after deletion.')
param kvPurgeProtection bool = true
param minReplicasCritical int = 2
param minReplicasDefault int = 1
param maxReplicas int = 10

@secure()
param pgAdminPassword string
@secure()
param jwtSecret string
@secure()
@description('Per-service DB passwords: { identity, inventory, sales, master_data, reporting, procurement, finance }')
param servicePasswords object

var suffix = substring(uniqueString(subscription().subscriptionId, resourceGroup().id), 0, 6)
var tags = {
  project: prefix
  managedBy: 'bicep'
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
    retentionDays: logRetentionDays
  }
}

module network 'modules/network.bicep' = {
  name: 'network'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
  }
}

module security 'modules/security.bicep' = {
  name: 'security'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
    peSubnetId: network.outputs.peSubnetId
    kvZoneId: network.outputs.kvZoneId
    workspaceId: monitoring.outputs.workspaceId
    kvPurgeProtection: kvPurgeProtection
    jwtSecret: jwtSecret
    pgAdminPassword: pgAdminPassword
    servicePasswords: servicePasswords
  }
}

module registry 'modules/registry.bicep' = {
  name: 'registry'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
    sku: acrSku
    identityPrincipalId: security.outputs.identityPrincipalId
  }
}

module data 'modules/data.bicep' = {
  name: 'data'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
    pgSubnetId: network.outputs.pgSubnetId
    pgZoneId: network.outputs.pgZoneId
    peSubnetId: network.outputs.peSubnetId
    blobZoneId: network.outputs.blobZoneId
    workspaceId: monitoring.outputs.workspaceId
    pgSkuName: pgSkuName
    pgTier: pgTier
    pgStorageGb: pgStorageGb
    pgHighAvailability: pgHighAvailability
    pgGeoRedundantBackup: pgGeoRedundantBackup
    pgAdminLogin: pgAdminLogin
    pgAdminPassword: pgAdminPassword
  }
}

module platform 'modules/platform-env.bicep' = {
  name: 'platform-env'
  params: {
    location: location
    prefix: prefix
    suffix: suffix
    tags: tags
    appsSubnetId: network.outputs.appsSubnetId
    workspaceName: monitoring.outputs.workspaceName
    zoneRedundant: zoneRedundant
    identityId: security.outputs.identityId
    kvUri: security.outputs.kvUri
    pgHost: data.outputs.pgHost
    pgAdminLogin: pgAdminLogin
  }
}

module apps 'modules/apps.bicep' = if (deployApps) {
  name: 'apps'
  params: {
    location: location
    tags: tags
    environmentId: platform.outputs.environmentId
    defaultDomain: platform.outputs.defaultDomain
    identityId: security.outputs.identityId
    acrLoginServer: registry.outputs.loginServer
    kvUri: security.outputs.kvUri
    pgHost: data.outputs.pgHost
    imageTag: imageTag
    publicBaseUrlOverride: publicBaseUrlOverride
    minReplicasCritical: minReplicasCritical
    minReplicasDefault: minReplicasDefault
    maxReplicas: maxReplicas
  }
}

module frontDoor 'modules/frontdoor.bicep' = if (enableFrontDoor && deployApps) {
  name: 'front-door'
  params: {
    prefix: prefix
    tags: tags
    frontendHost: 'frontend.${platform.outputs.defaultDomain}'
    gatewayHost: 'api-gateway.${platform.outputs.defaultDomain}'
  }
  dependsOn: [
    apps
  ]
}

output acrName string = registry.outputs.name
output acrLoginServer string = registry.outputs.loginServer
output keyVaultName string = security.outputs.kvName
output postgresHost string = data.outputs.pgHost
output environmentName string = platform.outputs.environmentName
output defaultDomain string = platform.outputs.defaultDomain
output gatewayUrl string = 'https://api-gateway.${platform.outputs.defaultDomain}'
output frontendUrl string = 'https://frontend.${platform.outputs.defaultDomain}'
output frontDoorHost string = (enableFrontDoor && deployApps) ? frontDoor.outputs.hostName : ''
