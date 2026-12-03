# NovaCorp ERP

A cloud-native Enterprise Resource Planning platform for a manufacturing company, built as a React frontend, a Spring Boot API gateway and seven domain microservices.

## What it can do

| Module | What it does |
|---|---|
| Identity | User login and authentication with JWT access and refresh tokens |
| Inventory | Stock tracking, publishes stock events to other modules |
| Sales | Sales orders, checks stock and master data |
| Master Data | Shared reference data used by all modules |
| Procurement | Purchasing, checks stock levels |
| Finance | Financial records fed by business events |
| Reporting | Reports built from events across modules |

## Platform features

- One entry point: the API gateway routes requests, checks JWT tokens, applies rate limits (Redis) and CORS rules
- Separate PostgreSQL database and database user for every service
- Event-driven messaging between modules with Kafka
- Database schema created automatically with Flyway migrations
- Health and metrics endpoints on every service (/actuator/health, /actuator/prometheus)
- React web interface served by nginx

## Run locally

    echo "JWT_SECRET=choose-a-long-random-value" > .env
    docker compose up --build

Frontend: http://localhost:18090 | API gateway: http://localhost:18080

## Azure deployment

Infrastructure as code in infra/, scripts in scripts/, pipelines in .github/workflows/. Details: [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).
Architecture: [diagram](docs/architecture/architecture-diagram.png) and [notes](docs/architecture/architecture-notes.pdf).

Planned Azure services: Container Apps, Container Registry, Key Vault with managed identity, private PostgreSQL, Log Analytics, GitHub Actions with OIDC.

## Built Status Table

Live Azure App URL: not deployed yet
Azure Resource Group: not assigned yet

| Component | Status | Notes |
|---|---|---|
| Bicep templates, scripts, pipelines | Partly Built | Code written, not deployed yet |
| Container Apps and Container Registry | Planned Only | Documented in architecture notes |
| Key Vault and managed identity | Planned Only | Documented in architecture notes |
| Private PostgreSQL | Planned Only | Documented in architecture notes |
| Log Analytics | Planned Only | Documented in architecture notes |

Change a row to Built only after you have seen it running in the Azure Portal.

## Team

- JEYARAJ SAMIRTHAN
- Gaginth: [@Gaginth](https://github.com/Gaginth)
- Vidurshanan: [@cit-25-02-0115-Vidurshanan](https://github.com/cit-25-02-0115-Vidurshanan)
