# NovaCorp ERP on Azure: deployment guide

Infrastructure as code for the CloudSpace v2.0 challenge repo. **The application code is not changed.**
Everything is configured through environment variables, the same ones `docker-compose.yml` uses.

## What gets deployed

| Layer | Azure resource | Notes |
|---|---|---|
| Edge (optional) | Front Door Premium + WAF | `-EnableFrontDoor`; managed rules, bot rules, rate limit on `/api/` |
| Compute | Container Apps (9 apps) | `frontend` and `api-gateway` public; 7 domain services internal only |
| Messaging / cache | `kafka`, `redis` Container Apps | Same images as compose; internal TCP, single replica, no persistence |
| Data | PostgreSQL Flexible Server 16 | Private (VNet injection), public access disabled, 7 databases, one role per service |
| Files | Storage account (ZRS) | Private endpoint only, shared key off, container `documents` |
| Secrets | Key Vault (RBAC) | Private endpoint, public access off; apps read via managed identity |
| Identity | One user-assigned managed identity | AcrPull on ACR, Key Vault Secrets User on the vault |
| Registry | ACR | Admin user disabled |
| Observability | Log Analytics + Application Insights | Container logs, Postgres and Key Vault diagnostics |
| CI/CD | GitHub Actions with OIDC | No client secret stored |

## Request flow

Browser -> (Front Door + WAF) -> `frontend` (nginx) -> browser calls `api-gateway` `/api/*` -> JWT check, rate limit (Redis) -> domain service over `http://<app-name>` -> Postgres (private) and Kafka (internal).
Domain services never have a public endpoint.

## Prerequisites

- Azure subscription, `az` CLI signed in (`az login`), role **Owner** (or Contributor + User Access Administrator), because the template creates role assignments.
- PowerShell 5.1 or 7. Docker is NOT needed (images are built in ACR with `az acr build`).
- The challenge repo cloned. Copy `infra/`, `scripts/`, `.github/workflows/`, `docs/` from this kit into its root.

## Deploy

```powershell
# from the repo root
az login
.\scripts\deploy-azure.ps1 -ResourceGroup rg-novacorp-dev -Location <region> -Environment dev
```

Pick a region that has Container Apps, Postgres Flexible and (for prod) availability zones. There is no Azure region in Sri Lanka; choose the closest allowed region or the one the organisers assigned.

The script: creates the resource group, generates secrets once into `%USERPROFILE%\.novacorp\<rg>.secrets.json` (outside the repo), deploys phase 1, runs the `job-db-init` job, builds 9 images in ACR, deploys the apps, then smoke-tests `/actuator/health`.

Useful switches: `-PlatformOnly` (stop before apps), `-SkipBuild` (images already in ACR), `-ImageTag x`, `-EnableFrontDoor`, `-Environment prod`.

## CI/CD

```powershell
.\scripts\setup-github-oidc.ps1 -ResourceGroup rg-novacorp-dev -Repo <owner>/<repo> -SetSecrets
```

| Workflow | Trigger | Does |
|---|---|---|
| `infra-validate.yml` | PR touching `infra/**` | `az bicep build` + lint, secret grep |
| `build-and-deploy-apps.yml` | push to `main` touching `services/**` or `frontend/**` | `az acr build` x9, new revision per app, gateway smoke test |
| `deploy-platform.yml` | manual | lint, what-if, deploy Bicep |

Repository variables used: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `AZURE_RESOURCE_GROUP`, `ACR_NAME`.
Secrets used (only by `deploy-platform.yml`): `PG_ADMIN_PASSWORD`, `JWT_SECRET`, `SERVICE_PASSWORDS_JSON`.

Note: `infra-validate.yml` fails the build if it finds `JWT_SECRET=<long value>` or `DB_PASSWORD=<value>` in the repo. The stock `docker-compose.yml` has hardcoded values; either move them to `.env` (Optional A in the runbook) or exclude that file in the workflow.

## Design decisions

1. **Postgres is private** (delegated subnet + private DNS, NSG allows 5432 only from the apps subnet). No `0.0.0.0` rule exists anywhere.
2. **Secrets only in Key Vault**, referenced by Container Apps with the managed identity. Nothing sensitive in the repo, in the template outputs or in app settings.
3. **One database and one role per service**, created by an idempotent job (`job-db-init`). The schema itself is created by the services' own Flyway migrations at startup.
4. **Gateway and frontend are the only public apps.** Everything else is internal ingress.
5. **Redis and Kafka run as containers** because the unchanged services only support `REDIS_HOST` and plaintext `KAFKA_BOOTSTRAP_SERVERS`. Managed Redis or Event Hubs would need application config changes.
6. **TLS to Postgres** is forced with `SPRING_DATASOURCE_URL=...?sslmode=require`.
7. The same `JWT_SECRET` secret feeds both `identity-service` and `api-gateway` (the compose file has them diverge; here they cannot).

## Scaling and HA

- HTTP scale rule (50 concurrent requests per replica for APIs), `minReplicas` 1 in dev, 2 in prod, max 3 (dev) / 10 (prod).
- Prod parameters: zone-redundant environment, Postgres zone-redundant HA, geo-redundant backups, ACR Premium.
- Probes on `/actuator/health` (startup, liveness, readiness).

## Known limits (be honest with the judges)

- **Kafka and Redis are single replica with no persistent volume.** A restart loses topic data and rate-limit counters. Acceptable for a demo; for production move to Event Hubs for Kafka and Azure Managed Redis (needs app config changes).
- With Front Door enabled, the Container Apps are still reachable on their own public hostnames. To force traffic through Front Door, add an IP restriction to the Front Door service tag or check the `X-Azure-FDID` header.
- Kafka advertised listener is `kafka:9092`; this relies on Container Apps resolving the app name for TCP ingress. Verify with the gateway logs after deploy.
- Templates were written without being compiled or deployed by the author. Run `az bicep build --file infra/azure/main.bicep` and `az deployment group what-if` first and fix anything they report.
- Container Apps reading Key Vault secrets through a **private** vault depends on the environment resolving the private DNS zone. If secret resolution fails at first deploy, check that the VNet link on `privatelink.vaultcore.azure.net` exists. Fallback: set Key Vault `publicNetworkAccess` to `Enabled` with the Container Apps outbound IPs allowed.
- DB names (`<svc>_db`), users (`<svc>_user`) and ports (8081-8087) match `docker-compose.yml`. If `application.yml` reads different variable names, adjust `modules/apps.bicep`.

## Verify

```powershell
az containerapp list -g <rg> --query "[].{n:name,state:properties.runningStatus}" -o table
curl https://<gateway-fqdn>/actuator/health          # 200
az containerapp job execution list -g <rg> -n job-db-init -o table
az containerapp logs show -g <rg> -n identity-service --tail 50
```

Log Analytics query: `ContainerAppConsoleLogs_CL | where ContainerAppName_s == "api-gateway" | take 50`

## Teardown

```powershell
.\scripts\teardown-azure.ps1 -ResourceGroup rg-novacorp-dev
```

## README "Built Status Table" (mark Built only after you saw it work)

| Component | Status | Evidence |
|---|---|---|
| Container Apps (9 apps) | Built / Partial | `az containerapp list` output |
| ACR + managed identity pull | Built / Partial | revision running |
| Key Vault + managed identity secrets | Built / Partial | apps start with keyvaultref secrets |
| PostgreSQL private access | Built / Partial | `publicNetworkAccess = Disabled` |
| Log Analytics | Built / Partial | query above returns rows |
| GitHub Actions CI/CD (OIDC) | Built / Partial | green run link |
| Front Door + WAF | Designed / Built | only if `-EnableFrontDoor` was deployed |
| Kafka / Redis (containers) | Built / Partial | gateway health, service logs |
| Multi-region DR, Managed Redis, Event Hubs | Designed | not deployed |
