// The 9 ERP container apps. Ports, env vars and DB names mirror docker-compose.yml.
// Inside Container Apps an internal app is reached as http://<app-name> (no port).
param location string
param tags object
param environmentId string
param defaultDomain string
param identityId string
param acrLoginServer string
param kvUri string
param pgHost string
param imageTag string
param publicBaseUrlOverride string = ''
param minReplicasCritical int = 2
param minReplicasDefault int = 1
param maxReplicas int = 10

var frontendUrl = empty(publicBaseUrlOverride) ? 'https://frontend.${defaultDomain}' : publicBaseUrlOverride
var gatewayUrl = empty(publicBaseUrlOverride) ? 'https://api-gateway.${defaultDomain}' : publicBaseUrlOverride

var domainServices = [
  { name: 'identity-service', port: 8081, db: 'identity', kafka: false, redis: false, jwt: true, critical: true, extraEnv: [] }
  { name: 'inventory-service', port: 8082, db: 'inventory', kafka: true, redis: true, jwt: false, critical: false, extraEnv: [] }
  {
    name: 'sales-service'
    port: 8083
    db: 'sales'
    kafka: true
    redis: false
    jwt: false
    critical: false
    extraEnv: [
      { name: 'INVENTORY_SERVICE_URL', value: 'http://inventory-service' }
      { name: 'MASTER_DATA_SERVICE_URL', value: 'http://master-data-service' }
    ]
  }
  { name: 'master-data-service', port: 8084, db: 'master_data', kafka: false, redis: false, jwt: false, critical: false, extraEnv: [] }
  { name: 'reporting-service', port: 8085, db: 'reporting', kafka: true, redis: false, jwt: false, critical: false, extraEnv: [] }
  {
    name: 'procurement-service'
    port: 8086
    db: 'procurement'
    kafka: true
    redis: false
    jwt: false
    critical: false
    extraEnv: [
      { name: 'INVENTORY_SERVICE_URL', value: 'http://inventory-service' }
    ]
  }
  { name: 'finance-service', port: 8087, db: 'finance', kafka: true, redis: false, jwt: false, critical: false, extraEnv: [] }
]

var domainEnvs = [for svc in domainServices: concat([
  { name: 'DB_HOST', value: pgHost }
  { name: 'DB_PORT', value: '5432' }
  { name: 'DB_NAME', value: '${svc.db}_db' }
  { name: 'DB_USER', value: '${svc.db}_user' }
  { name: 'DB_PASSWORD', secretRef: 'db-password' }
  // The JDBC URL in the services has no sslmode; Postgres Flexible Server requires TLS.
  { name: 'SPRING_DATASOURCE_URL', value: 'jdbc:postgresql://${pgHost}:5432/${svc.db}_db?sslmode=require' }
], svc.kafka ? [
  { name: 'KAFKA_BOOTSTRAP_SERVERS', value: 'kafka:9092' }
] : [], svc.redis ? [
  { name: 'REDIS_HOST', value: 'redis' }
] : [], svc.jwt ? [
  { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
] : [], svc.extraEnv)]

var domainSecrets = [for svc in domainServices: concat([
  {
    name: 'db-password'
    keyVaultUrl: '${kvUri}secrets/db-password-${replace(svc.db, '_', '-')}'
    identity: identityId
  }
], svc.jwt ? [
  {
    name: 'jwt-secret'
    keyVaultUrl: '${kvUri}secrets/jwt-secret'
    identity: identityId
  }
] : [])]

module domain 'containerapp.bicep' = [for (svc, i) in domainServices: {
  name: 'app-${svc.name}'
  params: {
    name: svc.name
    location: location
    tags: tags
    environmentId: environmentId
    identityId: identityId
    acrLoginServer: acrLoginServer
    image: '${acrLoginServer}/${svc.name}:${imageTag}'
    port: svc.port
    external: false
    env: domainEnvs[i]
    secrets: domainSecrets[i]
    minReplicas: svc.critical ? minReplicasCritical : minReplicasDefault
    maxReplicas: maxReplicas
  }
}]

module gateway 'containerapp.bicep' = {
  name: 'app-api-gateway'
  params: {
    name: 'api-gateway'
    location: location
    tags: tags
    environmentId: environmentId
    identityId: identityId
    acrLoginServer: acrLoginServer
    image: '${acrLoginServer}/api-gateway:${imageTag}'
    port: 8080
    external: true
    env: [
      { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
      { name: 'IDENTITY_SERVICE_URL', value: 'http://identity-service' }
      { name: 'INVENTORY_SERVICE_URL', value: 'http://inventory-service' }
      { name: 'SALES_SERVICE_URL', value: 'http://sales-service' }
      { name: 'MASTER_DATA_SERVICE_URL', value: 'http://master-data-service' }
      { name: 'REPORTING_SERVICE_URL', value: 'http://reporting-service' }
      { name: 'PROCUREMENT_SERVICE_URL', value: 'http://procurement-service' }
      { name: 'FINANCE_SERVICE_URL', value: 'http://finance-service' }
      { name: 'REDIS_HOST', value: 'redis' }
      { name: 'CORS_ALLOWED_ORIGINS', value: frontendUrl }
    ]
    secrets: [
      {
        name: 'jwt-secret'
        keyVaultUrl: '${kvUri}secrets/jwt-secret'
        identity: identityId
      }
    ]
    minReplicas: minReplicasCritical
    maxReplicas: maxReplicas
  }
}

module frontend 'containerapp.bicep' = {
  name: 'app-frontend'
  params: {
    name: 'frontend'
    location: location
    tags: tags
    environmentId: environmentId
    identityId: identityId
    acrLoginServer: acrLoginServer
    image: '${acrLoginServer}/frontend:${imageTag}'
    port: 80
    external: true
    env: [
      { name: 'API_BASE_URL', value: gatewayUrl }
    ]
    cpu: '0.25'
    memory: '0.5Gi'
    minReplicas: minReplicasDefault
    maxReplicas: maxReplicas
    healthPath: '/'
    concurrentRequests: '100'
  }
}

output gatewayFqdn string = gateway.outputs.fqdn
output frontendFqdn string = frontend.outputs.fqdn
