# java-aks-demo: Spring Boot on multi-region EKS, with CI/CD and Terraform

A practice/POC project: a small Spring Boot REST API backed by PostgreSQL,
built and deployed with GitHub Actions to **Amazon EKS in two AWS regions**,
with all infrastructure in **Terraform**. The app tier runs as a warm standby
in a second region; the database is a single **Amazon RDS for PostgreSQL**
instance (no cross-region database failover, by design).

> The repository name is historical: the first version ran on Azure (AKS).
> It now targets AWS (EKS).

- **Why it's built this way**: [docs/PLAN-eks-multi-region.md](docs/PLAN-eks-multi-region.md)
- **How to stand it up and tear it down**: [docs/SETUP.md](docs/SETUP.md)
- **What fails over (and what doesn't)**: [docs/DR-RUNBOOK.md](docs/DR-RUNBOOK.md)
- **How the Terraform, state, variables and secrets work**: [docs/TERRAFORM-GUIDE.md](docs/TERRAFORM-GUIDE.md)
- **Commands to inspect every resource**: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)

## Architecture

```
                    Route 53: api.<domain>  (failover routing + health checks)
                    PRIMARY │                        │ SECONDARY
          ┌─────────────────▼──────────┐   ┌─────────▼──────────────────┐
          │ us-east-1                   │   │ us-west-2                  │
          │  ALB  (from the Ingress)    │   │  ALB                       │
          │  EKS: app pods (2+)         │   │  EKS: app pods (1+)        │
          │  RDS PostgreSQL  ◄──────────┼───┼── app pods (via peering)   │
          │  Secrets Manager secret ────┼───┼─► replica secret           │
          │  ECR repository ────────────┼───┼─► replicated images        │
          └──────────────┬──────────────┘   └──────────────┬─────────────┘
                         └────────── VPC peering ──────────┘
```

Only us-east-1 has a database. The us-west-2 pods connect to it over VPC
peering, so the standby serves real data while us-east-1 is healthy. If the whole of
us-east-1 is lost, the standby can't serve (no database): see
[the DR runbook](docs/DR-RUNBOOK.md) for exactly what is and isn't covered.
Region-level database failover is intentionally out of scope.

## The app

| Endpoint | |
|---|---|
| `GET /api/hello` | Greeting that names the region |
| `GET /api/items`, `GET /api/items/{id}` | Read items from PostgreSQL |
| `POST /api/items` `{"name": "..."}` | Create an item |
| `GET /actuator/health/readiness` | Includes the DB check (used by K8s, the ALB and Route 53) |
| `GET /actuator/health/liveness` | Process health only, no DB (a DB outage must not restart pods) |

Every response carries an `X-Served-By-Region` header. Schema changes are
Flyway migrations in `src/main/resources/db/migration`.

```bash
docker compose up -d && mvn spring-boot:run     # local
mvn verify                                      # tests against real Postgres (Testcontainers)
```

## Pipelines (`.github/workflows`)

| Workflow | Trigger | What it does |
|---|---|---|
| `ci.yml` | every PR (and called by CD) | `mvn verify` with Testcontainers · hadolint · Docker build · Trivy image scan · Helm lint + kubeconform |
| `cd.yml` | push to `main` | CI again → build, scan, push to ECR (tag = commit SHA) → deploy us-east-1 → smoke test → deploy us-west-2 |
| `deploy-region.yml` | called by CD | Reads infra outputs from SSM, installs cluster add-ons, `helm upgrade --install --atomic`, smoke test over real TLS |
| `terraform.yml` | `infra/**` changes, nightly | fmt · validate · tflint · Trivy IaC scan → plan per stack as PR comment → apply on main (approval) · nightly drift detection |
| `dr-drill.yml` | manual | simulate a regional outage of the app tier, measure time to move traffic |

AWS access from GitHub uses **OIDC** (no stored AWS keys). Each workflow
assumes its own least-privilege IAM role, and the role trust policies only
accept tokens from this repo and the matching branch or GitHub Environment.

## Repository layout

```
src/                       Spring Boot app (+ Flyway migrations, Testcontainers tests)
Dockerfile                 2-stage build, non-root, container-aware JVM
docker-compose.yml         local Postgres
deploy/helm/java-aks-demo  Helm chart: Deployment, Service, Ingress(ALB), HPA, PDB, ExternalSecret
deploy/platform/install.sh cluster add-ons: AWS LB Controller, External Secrets, metrics-server
infra/bootstrap            state bucket (+ replica), GitHub OIDC provider, CI roles (local state)
infra/modules/region       one region: VPC, EKS, pod identities, ACM cert, SSM outputs (+ the RDS instance when is_primary)
infra/live/global          ECR + replication, DB credentials secret (+ replica), Route 53 zone
infra/live/us-east-1       primary region   (module "region", is_primary = true)
infra/live/us-west-2       secondary region (module "region", is_primary = false)
infra/live/peering         inter-region VPC peering
infra/live/dns             Route 53 health checks + failover records
```

Apply order: `bootstrap → global → us-east-1 → us-west-2 → peering → (first app deploy) → dns`.
Each stack has its own state file, so one region can be changed (or
recovered) without touching the other.
