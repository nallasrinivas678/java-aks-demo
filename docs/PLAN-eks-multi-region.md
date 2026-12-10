# Plan: CI/CD + Terraform + Multi-Region EKS with PostgreSQL (DR)

> A practice project / POC for interview prep. It moves this Spring Boot service from
> Azure (ACR + AKS) to AWS (ECR + EKS), adds a PostgreSQL database, and makes the whole
> stack survive the loss of an AWS region.
>
> Status: **implemented** (phases 1–7, with the database simplified to plain RDS, see §6), validated offline: tests pass against real
> Postgres, every Terraform stack passes `terraform validate` + tflint, the Helm chart
> lints/renders, workflows pass actionlint. Not yet applied to a real AWS account:
> follow [SETUP.md](SETUP.md). Decisions are recorded in §6.

---

## 0. Where the repo is today (analysis)

| Area | Current state | Gap for the target |
|---|---|---|
| App | Spring Boot 3.5, Java 17, two GET endpoints, data hard-coded in memory (`ItemController`) | No database, no persistence layer, no migrations, no config by environment |
| Tests | `@SpringBootTest` + MockMvc, 3 tests | No integration test against a real Postgres |
| Container | Good 2-stage `Dockerfile`, non-root user | No image scanning, no JVM container tuning, no `HEALTHCHECK`-equivalent needed (K8s probes cover it) |
| CI/CD | One workflow, runs only on **push to `main`**; builds, pushes to **ACR**, deploys to **AKS** with `kubectl set image` | No PR checks (broken code is found *after* merge), no security scans, no environments/approvals, no IaC pipeline, Azure-only |
| K8s | Raw manifests: Namespace, Deployment (2 replicas, probes, limits), `LoadBalancer` Service | Image pinned to `:latest`, no Ingress/TLS, no PDB/HPA, no config/secrets, single cluster |
| Infra | Created by hand with `az` CLI (see README §7) | No Terraform at all; nothing reproducible |
| DR | Single region (East US) | Need a second region, replicated DB, replicated images/secrets, DNS failover |

Naming note: **AKS** is Azure's Kubernetes service. Amazon's is **EKS** (Elastic Kubernetes
Service). The repo name stays as is; new code uses "eks".

---

## 1. Target architecture

```
                         Route 53 (failover routing + health checks)
                         api.<your-domain>
                       PRIMARY │                      │ SECONDARY
                ┌──────────────▼───────────┐ ┌────────▼─────────────────┐
                │ us-east-1                 │ │ us-west-2                │
                │  ALB (AWS LB Controller)  │ │  ALB                     │
                │  EKS cluster (3 AZs)      │ │  EKS cluster (3 AZs)     │
                │   java-aks-demo pods x2+  │ │   java-aks-demo pods x1+ │  ← warm standby
                │  Aurora PG  (WRITER)  ────┼─┼─► Aurora PG (READ-ONLY)  │  ← storage-level replication, ~1s lag
                │  Secrets Manager (primary)┼─┼─► replica secret         │
                │  ECR (source)  ───────────┼─┼─► ECR replica            │
                └───────────────────────────┘ └──────────────────────────┘
   Terraform state: S3 bucket (versioned, replicated) — kept OUT of the blast radius of either region
   GitHub Actions → AWS via OIDC (no stored keys)
```

### 1.1 DR strategy: pick one, and know the other three

This is the most common interview question in this area. The four AWS DR strategies,
cheapest/slowest to most expensive/fastest:

| Strategy | What runs in region 2 | RPO (data you can lose) | RTO (time to recover) |
|---|---|---|---|
| Backup & restore | Nothing; restore from snapshots/backups | Hours | Hours |
| Pilot light | DB replica only; compute created on failover | Seconds–minutes | Tens of minutes |
| **Warm standby** ✅ | DB replica **and** a scaled-down copy of the app | Seconds | Minutes |
| Multi-site active/active | Full copy taking live traffic | ~0 | ~0 |

**Recommendation: warm standby.** Reason you can say in an interview: PostgreSQL has a
single writer, so true active/active writes need either conflict handling (not something
Postgres does natively) or a different database. Warm standby gives RPO ≈ 1 s and RTO of a
few minutes at a fraction of the cost, and the secondary cluster is *already running and
proven*, so failover is "flip traffic + promote DB", not "build a cluster under pressure".

### 1.2 Database choice

| Option | How replication works | Failover | Cost (POC) |
|---|---|---|---|
| **Aurora PostgreSQL Global Database** ✅ (recommended) | Storage-level replication to the secondary region, typically < 1 s lag | Managed *switchover* (planned, no data loss) and *failover* (unplanned); a **global writer endpoint** follows the current primary, so the app needs no config change | Higher: needs memory-optimized (`db.r*`) instances (verify current supported classes in AWS docs) |
| RDS PostgreSQL + cross-region read replica | Postgres async streaming replication | Manual "promote read replica"; the new primary is a *standalone* DB, you rebuild replication afterwards; app endpoint must be switched | Low: can run on `db.t4g.micro/small` |

Aurora Global is the answer interviewers expect for "multi-region Postgres on AWS".
RDS replica is the budget option and teaches the manual steps. The Terraform `database`
module can be written so either is a variable switch — but start with one.

### 1.3 Every regional dependency must exist in both regions

A DR design fails if the secondary region still needs something that lives only in the
primary. Checklist:

- **Container images** → ECR cross-region replication (a region outage must not stop image pulls).
- **Secrets** (DB password) → Secrets Manager replica secret in region 2.
- **TLS certificates** → ACM certificates are regional; issue one per region.
- **IAM** → global, fine.
- **Terraform state** → S3 bucket must not live *only* in the region you're failing out of;
  enable versioning + cross-region replication (or keep state in a third region).
- **CI/CD** → the deploy workflow must be able to target region 2 alone.
- **DNS** → Route 53 is a global service with a 100% SLA data plane — good place for the switch.
- **Network path to the writer** → Aurora endpoints (including the global writer
  endpoint) resolve to *private* IPs in the writer's VPC. The standby region's pods
  must reach them (for readiness today; for every query after a switchover the other
  way), so the two VPCs are peered (`infra/live/peering`), with non-overlapping CIDRs.

---

## 2. Repository layout

> As built, two things differ from the first draft: cluster add-ons are installed by
> the deploy pipeline (`deploy/platform/install.sh`) rather than a Terraform `platform`
> module (keeps Kubernetes API access out of Terraform, so `plan` needs no cluster
> credentials), and there are `peering` and `dns` stacks instead of a `dns` module.
> The README has the final layout.

```
.github/workflows/
  ci.yml              # every PR: build, test, scan, lint (no deploy)
  cd.yml              # merge to main: build → push ECR → deploy us-east-1 → smoke → deploy us-west-2
  terraform.yml       # infra/** changes: fmt/validate/lint/scan → plan on PR → apply on merge (with approval)
  dr-failover.yml     # manual: run a DR drill (switchover / failover) and verify
src/                  # app (stays where it is)
deploy/helm/java-aks-demo/
  Chart.yaml
  templates/          # deployment, service, ingress, hpa, pdb, serviceaccount, externalsecret
  values.yaml
  values-us-east-1.yaml
  values-us-west-2.yaml
infra/
  bootstrap/          # one-time: S3 state bucket, GitHub OIDC provider, CI IAM roles
  modules/
    network/          # VPC, 3 AZs, public/private subnets, NAT
    eks/              # cluster, managed node group, add-ons, access entries, pod identity
    database/         # Aurora global cluster member (or RDS + replica)
    ecr/              # repo + replication rule + lifecycle policy
    platform/         # Helm releases: AWS LB Controller, External Secrets, metrics-server
    dns/              # Route 53 health checks + failover records
  live/
    global/           # ECR, Aurora *global cluster* object, Route 53 zone/records, IAM
    us-east-1/        # network + eks + database(primary) + platform
    us-west-2/        # network + eks + database(secondary) + platform
docker-compose.yml    # local Postgres for development
docs/
```

Why **separate state per region** (`live/us-east-1`, `live/us-west-2`, `live/global`):
blast radius. If us-east-1 is down, you must still be able to `terraform plan/apply`
us-west-2 without Terraform trying to refresh resources in a dead region.

---

## 3. Phased plan (build it in this order)

Each phase ends with something you can demo and explain.

### Phase 1 — App: add PostgreSQL (local only, no cloud cost)

**Changes**
1. `pom.xml`: add `spring-boot-starter-data-jpa`, `org.postgresql:postgresql`,
   `flyway-core` + `flyway-database-postgresql`; test deps `spring-boot-testcontainers`,
   `org.testcontainers:postgresql`, `org.testcontainers:junit-jupiter`.
2. `Item` record → JPA `@Entity`; add `ItemRepository extends JpaRepository<Item, Long>`.
3. `ItemController`: read from repository; add `POST /api/items` so there's a *write* path
   (you need writes to demonstrate RPO and read-only behaviour in the standby).
4. Flyway migration `src/main/resources/db/migration/V1__create_items.sql` (table + 3 seed rows).
   Schema is versioned with the code; Hibernate `ddl-auto=validate`, never `update`, in prod.
5. Externalised config — no credentials in the repo:
   ```properties
   spring.datasource.url=${DB_URL:jdbc:postgresql://localhost:5432/items}
   spring.datasource.username=${DB_USERNAME:app}
   spring.datasource.password=${DB_PASSWORD:app}
   spring.jpa.hibernate.ddl-auto=validate
   management.endpoint.health.group.readiness.include=readinessState,db
   server.shutdown=graceful
   ```
   Including `db` in the readiness group means a pod that can't reach the DB stops getting
   traffic — and Route 53 health checks hitting that endpoint fail the region over.
6. `docker-compose.yml` with `postgres:16` for local runs.
7. Tests: `@SpringBootTest` + `@ServiceConnection` Testcontainers Postgres, so tests run
   against real Postgres (Docker is available on GitHub-hosted runners).

**Failover-aware details (good interview talking points)**
- **JVM DNS caching**: Aurora failover works by changing what a DNS name points to. The JVM
  can cache DNS; set `networkaddress.cache.ttl=5` (via `JAVA_TOOL_OPTIONS`
  `-Dsun.net.inetaddr.ttl=5` or `java.security`) so pods follow the new writer.
- **HikariCP**: set `maxLifetime` below DB-side timeouts and a short `connectionTimeout`
  so dead connections to the old writer are dropped quickly.
- **Read-only standby**: until promotion, writes in us-west-2 fail. With Aurora's global
  writer endpoint the app always targets the current primary; for local *reads* you can
  add a second (reader) datasource later — keep it simple first.

**Done when**: `docker compose up -d && ./mvnw verify` passes and `POST`/`GET` work locally.

### Phase 2 — CI on pull requests (`ci.yml`)

Today nothing runs until code is already on `main`. Shift left:

```yaml
on:
  pull_request:
  push:
    branches: [main]
```

Jobs (parallel where possible):
1. **build-test**: `./mvnw -B verify` (unit + Testcontainers integration tests); upload
   JUnit/JaCoCo reports as artifacts; optional coverage gate.
2. **code-quality** (optional): Checkstyle / SpotBugs, or SonarCloud.
3. **dependency-scan**: OWASP Dependency-Check or `actions/dependency-review-action`.
4. **container**: `hadolint` the Dockerfile → `docker build` (no push on PRs) → **Trivy**
   scan the image, fail on HIGH/CRITICAL.
5. **k8s-lint**: `helm lint` + `helm template | kubeconform` to catch broken manifests.

Then turn on **branch protection** for `main`: require PR + these checks green. That's the
real safety gate (the README's current "gate" only protects deploys, not `main`).

Concepts to be able to explain: workflow vs job vs step, `needs`, matrix builds, caching,
artifacts, concurrency groups (`concurrency: ci-${{ github.ref }}` cancels stale runs),
least-privilege `permissions:`.

### Phase 3 — Terraform bootstrap (`infra/bootstrap`)

The chicken-and-egg problem: Terraform needs a state bucket, which must be created first.
`bootstrap` is applied **once, locally**, with local state (then optionally migrated).

Creates:
1. **S3 state bucket**: versioning on, encryption (SSE-KMS), public access blocked,
   cross-region replication to the other region. Locking with S3 native lockfiles
   (`use_lockfile = true`, Terraform ≥ 1.11) — the older DynamoDB lock table is deprecated.
2. **GitHub OIDC identity provider** (`token.actions.githubusercontent.com`).
3. **IAM roles** for CI, each trusting only this repo via the token's `sub` claim:
   - `gh-terraform-plan` — read-only, assumable from PRs (`repo:<owner>/java-aks-demo:pull_request`).
   - `gh-terraform-apply` — admin-ish, only from the `production` environment
     (`repo:<owner>/java-aks-demo:environment:production`).
   - `gh-deploy` — ECR push + `eks:DescribeCluster`, only from `main`/environment.

This replaces Azure's app registration + federated credential from the README one-for-one.

### Phase 4 — Single-region infrastructure (us-east-1)

Build everything in one region first; only add the second region once this works.

1. **network** module (or `terraform-aws-modules/vpc/aws`): VPC `10.10.0.0/16`, 3 AZs,
   public subnets (ALB) + private subnets (nodes, DB). POC: `single_nat_gateway = true` to save
   cost; prod: one NAT per AZ. Tag subnets `kubernetes.io/role/elb` / `internal-elb` so the
   LB controller can discover them. **Use a different CIDR in us-west-2** (`10.20.0.0/16`) so
   the VPCs could be peered later.
2. **eks** module (or `terraform-aws-modules/eks/aws`):
   - Managed node group in private subnets (e.g., 2× `t3.medium`), spread over AZs.
   - **Access entries** (the current way to grant IAM principals cluster access; replaces
     editing the `aws-auth` ConfigMap) for your user and the `gh-deploy` role.
   - Add-ons: `vpc-cni`, `coredns`, `kube-proxy`, `eks-pod-identity-agent`.
   - **EKS Pod Identity** (or the older IRSA) so pods get AWS permissions without keys.
3. **ecr**: repository, image tag immutability, scan on push, lifecycle policy (keep last N).
4. **database**: Aurora PostgreSQL in private subnets, security group allowing 5432 only
   from the EKS node/cluster security group, encryption, automated backups, deletion
   protection (off for the POC so you can destroy). Master password via
   `manage_master_user_password = true` (RDS stores/rotates it in Secrets Manager).
5. **platform** (Helm releases via the Terraform `helm` provider, or a separate step):
   AWS Load Balancer Controller, External Secrets Operator, metrics-server.

Explain-out-loud topics: why private subnets for nodes and DB, what NAT is for, how the
VPC CNI gives pods VPC IPs, IRSA vs Pod Identity, why `terraform-aws-modules` vs writing
your own (speed vs learning/control), `plan` vs `apply`, state, drift, `-target` (avoid),
`for_each` vs `count`, data sources, outputs feeding other stacks
(`terraform_remote_state` or SSM parameters).

### Phase 5 — Helm chart + CD to one region (`cd.yml`)

**Helm chart** replaces `k8s/*.yaml` (raw manifests can't vary per region cleanly):
- Deployment: image repo/tag from values (never `:latest`), probes, resources,
  `topologySpreadConstraints` across AZs, `preStop` sleep + graceful shutdown for
  zero-dropped-requests rollouts, env from ConfigMap + Secret.
- Service `ClusterIP` + **Ingress** (`ingressClassName: alb`) → ALB with ACM cert (HTTPS).
- `PodDisruptionBudget` (minAvailable 1), `HorizontalPodAutoscaler` (CPU-based).
- `ExternalSecret` pulling the DB credentials from Secrets Manager into a K8s Secret.
- `ServiceAccount` bound to an IAM role via Pod Identity.

**CD workflow** (on push to `main`, after CI passes):
1. `aws-actions/configure-aws-credentials` with OIDC → assume `gh-deploy`.
2. `aws-actions/amazon-ecr-login` → `docker build` → push `…/java-aks-demo:${{ github.sha }}`.
   (Optional: sign with cosign, generate SBOM with syft.)
3. Job `deploy-us-east-1`, `environment: production` (required reviewers = manual approval gate):
   `aws eks update-kubeconfig` → `helm upgrade --install --atomic --wait --timeout 5m
   -f values.yaml -f values-us-east-1.yaml --set image.tag=$SHA`.
   `--atomic` auto-rolls back if the rollout fails.
4. **Smoke test**: `curl` the ALB / domain `/actuator/health` and `/api/items`.

Migration from the current Azure workflow, step for step:
| Azure (today) | AWS (target) |
|---|---|
| `azure/login@v2` (OIDC) | `aws-actions/configure-aws-credentials@v4` (OIDC) |
| `az acr login` + push to ACR | `aws-actions/amazon-ecr-login@v2` + push to ECR |
| `azure/aks-set-context@v4` | `aws eks update-kubeconfig --region … --name …` |
| `kubectl apply` + `kubectl set image` | `helm upgrade --install --atomic` |
| Service type `LoadBalancer` | Ingress → ALB via AWS Load Balancer Controller |

### Phase 6 — Second region + DR

1. `live/us-west-2`: same modules, different variables (CIDR, node count = 1–2).
2. **Aurora Global Database**: `aws_rds_global_cluster` in `live/global`; primary
   `aws_rds_cluster` in us-east-1 and secondary cluster in us-west-2 both reference
   `global_cluster_identifier`. Secondary has no master credentials of its own.
3. **ECR replication** rule → us-west-2. **Secrets Manager** replica in us-west-2.
4. **ACM cert** in us-west-2; ALB in us-west-2 via the same chart + `values-us-west-2.yaml`
   (`replicaCount: 1`, HPA can scale it up on failover).
5. **Route 53**: hosted zone for your domain; health check on each region's
   `https://<alb>/actuator/health/readiness`; **failover routing** — PRIMARY record →
   us-east-1 ALB (alias, evaluate target health), SECONDARY → us-west-2 ALB.
   *No domain?* Alternatives: AWS Global Accelerator (static anycast IPs, health-based
   routing, no domain needed, extra cost), or demo the health checks + manual switch.
6. **CD**: after us-east-1 succeeds + smoke test passes, deploy the same image tag to
   us-west-2 (sequential = region-by-region rollout; a bad release never hits both at once).
7. **Terraform pipeline (`terraform.yml`)**: path filter `infra/**`; matrix over stacks
   (`global`, `us-east-1`, `us-west-2`):
   - PR: `terraform fmt -check`, `validate`, `tflint`, `checkov`/`trivy config` → `plan`,
     post the plan as a PR comment (plan role, read-only).
   - Merge: `apply` the saved plan, gated by the `production` environment (apply role).
   - Scheduled nightly `plan -detailed-exitcode` = **drift detection**.

### Phase 7 — DR drill (`dr-failover.yml`, manual `workflow_dispatch`)

Practising failover is part of the design — an untested DR plan is a hope, not a plan.

**Planned switchover** (no data loss, e.g. region maintenance):
1. `aws rds switchover-global-cluster --global-cluster-identifier … --target-db-cluster-identifier <us-west-2 ARN>`
2. Scale us-west-2 deployment up (or let HPA do it).
3. Fail the primary health check / flip Route 53 (or let health checks do it).
4. Verify: `POST /api/items` succeeds via the domain; check which region answered
   (add a `X-Region` response header from an env var — easy and very demo-friendly).
5. Switch back the same way.

**Unplanned failover** (simulate region loss): scale the us-east-1 deployment to 0 → Route 53
health check fails → traffic moves to us-west-2 → `aws rds failover-global-cluster
--allow-data-loss` promotes us-west-2 → writes resume. Measure the real RTO with timestamps
and the RPO from replication lag (`AuroraGlobalDBReplicationLag` metric).

Write a short runbook in `docs/` with the measured numbers — great interview material
("we measured RTO of N minutes, here's what dominated it: DNS TTL / health check interval /
DB promotion").

### Phase 8 — Stretch goals (pick any)

- **GitOps**: Argo CD in each cluster pulling from the repo (pull model vs today's push
  model: no cluster credentials in CI, continuous drift correction).
- **Progressive delivery**: Argo Rollouts canary with automated analysis.
- **Karpenter** for node autoscaling instead of fixed node groups.
- **Observability**: CloudWatch Container Insights or Prometheus/Grafana; alarms on
  5xx rate, replication lag, health-check status.
- **Multiple environments**: `dev` (single region, small) and `prod` (two regions) via
  Terraform variable files / workspaces vs directories (know the trade-off).

---

## 4. Cost and safety

Rough on-demand figures (us-east-1 / us-west-2, check current pricing): EKS control plane
≈ $0.10/h per cluster; NAT gateway ≈ $0.045/h each + data; Aurora `db.r6g.large`
≈ $0.25–0.30/h per instance; ALB ≈ $0.02/h + LCUs; 2× `t3.medium` nodes ≈ $0.08/h.
Two regions with Aurora Global is roughly **$1–1.50/hour** while running — around $700+/month
if left on. So:

- Treat infrastructure as **ephemeral**: `apply` → practise → `destroy` the same day.
  Being able to recreate everything from zero is itself the point of IaC.
- Set an **AWS Budget** alert (e.g., $25) before the first apply.
- POC shortcuts: single NAT per region, small nodes, RDS replica option, deletion
  protection off. Say in interviews which of these you'd reverse for production.
- Never commit secrets or `*.tfstate`; add `.terraform/`, `*.tfstate*`, `*.tfvars` (if
  they hold anything sensitive) to `.gitignore`.
- Remove the Azure workflow (or set it to `workflow_dispatch` only) so pushes stop trying
  to reach the torn-down ACR/AKS.

---

## 5. Interview questions this project prepares you for

- Walk me through your CI/CD pipeline. Where are the quality gates? How do you roll back?
- How does GitHub Actions authenticate to AWS without access keys? (OIDC, `sub` claim, trust policy)
- How do you structure Terraform for multiple regions/environments? Why split state?
- Where is your Terraform state and what happens if that region goes down?
- RPO vs RTO? Which DR strategy did you pick and why?
- How does Aurora Global Database replicate? Switchover vs failover?
- How does traffic move to the other region? What limits how fast? (health check interval ×
  failure threshold, DNS TTL, client caching)
- How do pods get AWS permissions? (Pod Identity / IRSA) How do they get DB secrets?
- How do you achieve zero-downtime deploys on Kubernetes? (readiness probes, rolling update,
  PDB, preStop, graceful shutdown)
- How do you handle DB schema changes during rolling deploys? (Flyway, backward-compatible
  "expand/contract" migrations)
- What would you change to make this production-grade?

---

## 6. Decisions (made 2026-12-10)

1. **DB**: ~~Aurora PostgreSQL Global Database~~ → changed to a single **Amazon RDS for PostgreSQL** instance in us-east-1, with no database failover (cheaper and simpler). Consequence: only the app tier is multi-region; a full us-east-1 loss is an outage. See [DR-RUNBOOK.md](DR-RUNBOOK.md). Sections 1.1/1.2 above describe the original Aurora design and remain useful as the interview answer for "how would you add database DR".
2. **Regions**: us-east-1 (primary), us-west-2 (secondary).
3. **Domain**: own domain, Route 53 failover routing.
4. **Deploy model**: GitHub Actions + Helm (Argo CD is a stretch goal).
5. **Azure workflow**: deleted (with the raw `k8s/` manifests, replaced by the Helm chart).
6. **Terraform style**: community `vpc`/`eks`/`eks-pod-identity` modules; database, ECR,
   DNS, peering, certificates and IAM hand-written.
