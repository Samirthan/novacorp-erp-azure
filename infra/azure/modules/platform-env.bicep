param location string
param prefix string
param suffix string
param tags object
param appsSubnetId string
param workspaceName string
param zoneRedundant bool = false
param identityId string
param kvUri string
param pgHost string
param pgAdminLogin string

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: workspaceName
}

// ---------------------------------------------------------------- Container Apps environment (VNet integrated)
resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${prefix}-${suffix}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: law.properties.customerId
        sharedKey: law.listKeys().primarySharedKey
      }
    }
    vnetConfiguration: {
      infrastructureSubnetId: appsSubnetId
      internal: false
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    zoneRedundant: zoneRedundant
  }
}

var uami = {
  type: 'UserAssigned'
  userAssignedIdentities: {
    '${identityId}': {}
  }
}

// ---------------------------------------------------------------- Redis (internal TCP; the gateway only supports REDIS_HOST, no password)
resource redis 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'redis'
  location: location
  tags: tags
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        transport: 'tcp'
        targetPort: 6379
        exposedPort: 6379
      }
    }
    template: {
      containers: [
        {
          name: 'redis'
          image: 'docker.io/library/redis:7-alpine'
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
}

// ---------------------------------------------------------------- Kafka (single-node KRaft, internal TCP, same image as docker-compose)
resource kafka 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'kafka'
  location: location
  tags: tags
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        transport: 'tcp'
        targetPort: 9092
        exposedPort: 9092
      }
    }
    template: {
      containers: [
        {
          name: 'kafka'
          image: 'docker.io/apache/kafka:3.8.0'
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            { name: 'KAFKA_NODE_ID', value: '1' }
            { name: 'KAFKA_PROCESS_ROLES', value: 'controller,broker' }
            { name: 'KAFKA_LISTENERS', value: 'PLAINTEXT://:9092,CONTROLLER://:9093' }
            { name: 'KAFKA_ADVERTISED_LISTENERS', value: 'PLAINTEXT://kafka:9092' }
            // compose uses kafka:9093; inside Container Apps the controller listener must resolve to itself
            { name: 'KAFKA_CONTROLLER_QUORUM_VOTERS', value: '1@localhost:9093' }
            { name: 'KAFKA_CONTROLLER_LISTENER_NAMES', value: 'CONTROLLER' }
            { name: 'KAFKA_LISTENER_SECURITY_PROTOCOL_MAP', value: 'CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT' }
            { name: 'KAFKA_INTER_BROKER_LISTENER_NAME', value: 'PLAINTEXT' }
            { name: 'KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR', value: '1' }
            { name: 'KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR', value: '1' }
            { name: 'KAFKA_TRANSACTION_STATE_LOG_MIN_ISR', value: '1' }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
}

// ---------------------------------------------------------------- db-init job: creates <svc>_user roles and <svc>_db databases
var dbKeys = [
  'identity'
  'inventory'
  'sales'
  'master_data'
  'reporting'
  'procurement'
  'finance'
]

var pwSecrets = [for k in dbKeys: {
  name: 'pw-${replace(k, '_', '-')}'
  keyVaultUrl: '${kvUri}secrets/db-password-${replace(k, '_', '-')}'
  identity: identityId
}]

var pwEnv = [for k in dbKeys: {
  name: 'PW_${k}'
  secretRef: 'pw-${replace(k, '_', '-')}'
}]

var initScript = '''
set -eu
for s in identity inventory sales master_data reporting procurement finance; do
  eval "pw=\$PW_$s"
  u="${s}_user"
  d="${s}_db"
  echo "== $s: role $u, database $d"
  psql -v ON_ERROR_STOP=1 -v u="$u" -v d="$d" -v pw="$pw" -d postgres <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'u', :'pw') WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'u') \gexec
SELECT format('ALTER ROLE %I PASSWORD %L', :'u', :'pw') \gexec
SELECT format('GRANT %I TO %I', :'u', current_user) \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'d', :'u') WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'d') \gexec
SQL
done
echo "db-init finished"
'''

resource dbInit 'Microsoft.App/jobs@2024-03-01' = {
  name: 'job-db-init'
  location: location
  tags: tags
  identity: uami
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 600
      replicaRetryLimit: 1
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      secrets: concat([
        {
          name: 'pg-admin'
          keyVaultUrl: '${kvUri}secrets/pg-admin-password'
          identity: identityId
        }
      ], pwSecrets)
    }
    template: {
      containers: [
        {
          name: 'db-init'
          image: 'docker.io/library/postgres:16-alpine'
          command: [
            '/bin/sh'
            '-c'
          ]
          args: [
            initScript
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: concat([
            { name: 'PGHOST', value: pgHost }
            { name: 'PGPORT', value: '5432' }
            { name: 'PGUSER', value: pgAdminLogin }
            { name: 'PGPASSWORD', secretRef: 'pg-admin' }
            { name: 'PGSSLMODE', value: 'require' }
          ], pwEnv)
        }
      ]
    }
  }
}

output environmentId string = env.id
output environmentName string = env.name
output defaultDomain string = env.properties.defaultDomain
output dbInitJobName string = dbInit.name
output redisName string = redis.name
output kafkaName string = kafka.name
