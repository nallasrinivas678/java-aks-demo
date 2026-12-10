# How the Terraform in this repo works

## 1. The mental model

Terraform compares three things:

```
  your code (.tf files, in Git)  ──┐
                                   ├─►  terraform plan  ─►  a list of changes  ─►  terraform apply
  the state (what Terraform        │
  believes exists, in S3)      ────┤
  reality (what AWS says exists) ──┘   (plan "refreshes" state from AWS first)
```

- `terraform init`: downloads providers (the AWS plugin) and modules, and connects to the state backend.
- `terraform plan`: shows what *would* change; changes nothing.
- `terraform apply`: makes the change, then records the result in state.
- **State** maps each resource in code to a real object (`aws_db_instance.this[0]` → `java-aks-demo-us-east-1`).
  Lose the state and Terraform no longer knows it owns anything.

## 2. The stacks (separate states) and their order

```
bootstrap  ──►  global  ──►  us-east-1  ──►  us-west-2  ──►  peering  ──►  [deploy app]  ──►  dns
 (local state)   └──────────── each has its own state file in the S3 bucket ───────────────────┘
```

| Stack | Creates | Why separate |
|---|---|---|
| `infra/bootstrap` | state bucket (+ replica), GitHub OIDC provider, CI IAM roles | Must exist before anything can store state. Its own state is **local** |
| `infra/live/global` | ECR, DB credentials secret, Route 53 zone | Shared by both regions |
| `infra/live/us-east-1` | VPC, EKS, **RDS**, ACM cert, SSM params | Primary region |
| `infra/live/us-west-2` | VPC, EKS, ACM cert, SSM params (no DB) | Standby; can be planned/applied without touching us-east-1 |
| `infra/live/peering` | VPC peering + routes | Needs both VPCs to exist |
| `infra/live/dns` | Route 53 health checks + failover records | Needs the ALBs, which exist only after the first app deploy |

One `module "region"` (`infra/modules/region`) is called by both region
stacks with different inputs. `is_primary = true` is the only switch that
adds the database. Splitting state limits the blast radius: a bad apply in
one stack can't touch the others, and each plan is small and fast.

## 3. Where things are stored

| What | Where |
|---|---|
| Terraform **code** | This Git repo, `infra/` |
| Terraform **state** (all stacks except bootstrap) | S3 bucket `java-aks-demo-tfstate-<account-id>`, one object per stack: `global/terraform.tfstate`, `us-east-1/terraform.tfstate`, … |
| State **protection** | Versioning (every write kept), encryption (AES-256), public access blocked, TLS-only policy, replicated to `…-replica` in us-west-2 |
| State **lock** | S3-native: a `terraform.tfstate.tflock` object next to the state (`use_lockfile = true`). No DynamoDB table needed |
| Bootstrap's own state | `infra/bootstrap/terraform.tfstate` on **your machine** (git-ignored). Chicken-and-egg: the bucket can't hold the state that creates it |
| Provider/module versions | `required_providers` constraints + `.terraform.lock.hcl` (committed; pins exact provider builds) |
| **Plans** | Not stored. In CI a plan is printed and posted as a PR comment; apply re-plans |

The backend is declared as a *partial* configuration:

```hcl
backend "s3" { key = "us-east-1/terraform.tfstate"  region = "us-east-1"  encrypt = true  use_lockfile = true }
```

The bucket name contains your account ID, and backend blocks can't use
variables, so it's supplied at init time:
`terraform init -backend-config="bucket=<name>"`.

Useful: `terraform state list`, `terraform state show <addr>`,
`aws s3api list-object-versions --bucket <bucket>` (see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md)).

## 4. How variables get their values

Terraform picks a value for each `variable` in this order (later wins):
default in code → `terraform.tfvars` → `TF_VAR_<name>` environment variable → `-var` on the command line.

| Variable | Where it's set | Notes |
|---|---|---|
| `domain_name`, `create_hosted_zone` (global) | `infra/live/global/terraform.tfvars` (committed) | Not secret |
| `state_bucket` (region/peering/dns stacks) | env var `TF_VAR_state_bucket` (laptop: you export it; CI: from the GitHub variable `TF_STATE_BUCKET`) | Used to read other stacks' state |
| backend `bucket` | `-backend-config` at `init` | Same value |
| `cluster_admin_principal_arns` | default `[]`, or `TF_VAR_...` | Your own IAM principal |
| Region module inputs (CIDRs, node sizes, `is_primary`) | hard-coded in `live/<region>/main.tf` | What makes the regions differ |
| Values **from other stacks** (secret name, hosted zone ID, DB engine version, VPC IDs) | `data "terraform_remote_state"` reads the other stack's `output`s from S3 | Why the apply order matters |
| Values the **app pipeline** needs from Terraform (cluster name, cert ARN, DB host, ECR URL) | Terraform writes SSM parameters under `/java-aks-demo/<region>/...`; the deploy workflow reads them | A contract between the two pipelines: neither parses the other's files or state |

## 5. Secrets: what exists, where it lives, how it moves

| Secret | Created by | Stored in | Reaches the app how |
|---|---|---|---|
| **DB password** | `global` stack: an *ephemeral* random password | AWS Secrets Manager `java-aks-demo/db-credentials` (+ replica in us-west-2). Written with a *write-only* argument | → RDS master password (also write-only, read from Secrets Manager during apply) → **External Secrets Operator** copies it into a Kubernetes Secret `java-aks-demo-db` → pod env vars `DB_USERNAME`/`DB_PASSWORD` → Spring |
| **AWS credentials for CI** | None exist | n/a | GitHub issues a short-lived OIDC token; AWS STS exchanges it for temporary credentials (1 h) for a specific IAM role |
| **AWS credentials for pods** | None exist | n/a | EKS Pod Identity: a ServiceAccount is mapped to an IAM role and the agent hands out temporary credentials |
| **Your laptop** | You | `~/.aws` (use SSO) | n/a |

What this achieves:
- The password is **not in Git, not in Terraform state, not in plan output, not in a GitHub secret, not in the Helm values.**
  *Ephemeral* resources and *write-only* arguments (`secret_string_wo`, `password_wo`, Terraform ≥ 1.11) exist exactly so a value can pass through Terraform without being persisted.
- Nothing long-lived to leak: the GitHub "variables" (role ARNs, bucket name) are not secrets; they're useless without a token minted by a run of **this repo on an allowed branch/Environment**.

Honest caveats (good to volunteer in an interview):
- The password does exist in clear text in Secrets Manager, in the Kubernetes Secret (base64, readable by cluster admins), and in the pod's environment. Production hardening: KMS CMK on the secret, `etcd` encryption (EKS encrypts secrets by default), mount as a file instead of env vars, rotation.
- **Rotation:** bump `db_password_version` in `infra/live/global/variables.tf`, apply `global` (new secret value), apply `us-east-1` (RDS picks up the new password via `password_wo_version`), then restart the pods (env vars are read at start) after the ExternalSecret refreshes (hourly, or `kubectl annotate externalsecret ... force-sync=$(date +%s) --overwrite`).
- State still holds non-secret but sensitive-ish facts (ARNs, endpoints), which is why the bucket is locked down.

## 6. How a value travels end to end

```
Terraform (infra/live/us-east-1)
  ├─ creates RDS ─────────────► SSM  /java-aks-demo/us-east-1/db_host
  ├─ creates EKS, cert, VPC ──► SSM  /java-aks-demo/<region>/{cluster_name,vpc_id,certificate_arn,image_repository,app_hostname}
  └─ (global) creates secret ─► Secrets Manager java-aks-demo/db-credentials

GitHub Actions deploy job (assumes gh-deploy role via OIDC)
  ├─ reads the SSM parameters above
  ├─ helm upgrade --set image.repository=… --set image.tag=<commit SHA>
  │                --set db.host=<db_host> --set ingress.certificateArn=<cert ARN>
  └─ pod env: DB_URL = jdbc:postgresql://<db_host>:5432/items, APP_REGION = <region>

Cluster (External Secrets Operator, via Pod Identity)
  └─ Secrets Manager (this region's copy) ─► K8s Secret java-aks-demo-db ─► DB_USERNAME / DB_PASSWORD
```

## 7. How the CI pipeline runs Terraform (`.github/workflows/terraform.yml`)

| Event | Job | AWS role (via OIDC) | What it does |
|---|---|---|---|
| Pull request touching `infra/**` | `static` | none | `fmt -check`, `validate`, tflint, Trivy IaC scan |
| " | `plan` (one per stack) | `gh-terraform-plan` (read-only) | `terraform plan`, posted as a PR comment |
| Merge to `main` | `apply` | `gh-terraform-apply` (admin), only in the `production-infra` Environment, which can require your approval | `init` + `apply -auto-approve` for each stack in order |
| Nightly | `plan` | `gh-terraform-plan` | Fails if `-detailed-exitcode` is 2: someone changed AWS by hand (**drift**) |

Why the roles differ: the role's *trust policy* checks the token's `sub`
claim (`repo:<owner>/<repo>:pull_request`, `…:environment:production-infra`,
…). A pull request from a branch can plan but can never apply.

Everyday commands: `terraform fmt -recursive`, `terraform validate`,
`terraform plan -out tfplan`, `terraform apply tfplan`,
`terraform output`, `terraform state list|show|mv|rm`,
`terraform import`, `terraform apply -replace=<addr>`,
`terraform force-unlock <id>` (only if a crashed run left a stale lock).
Avoid `-target` except to recover.

## 8. Gotchas you'll hit

- **Order:** `global` must be applied before the region stacks (they read its outputs); `dns` only after the first app deploy.
- **First apply of a region takes 20+ min:** EKS control plane + nodes + RDS.
- **`destroy` hangs on the VPC:** the ALB/security groups the controller created still exist. Delete the app (Ingress) first: see the teardown in [SETUP.md](SETUP.md).
- **Certificate stuck "pending validation":** the domain's NS records at your registrar don't point to the Route 53 zone yet.
- **Engine version drift:** `engine_version = "16"` lets AWS pick/patch the minor version, so the code ignores later changes to it.
