# Setup guide: from an empty AWS account to two regions, and back to nothing

Read the [plan](PLAN-eks-multi-region.md) first if you
want the "why". This page is the "how", in the order you do it.

> **Cost warning.** Two EKS clusters + two Aurora `db.r6g.large` instances +
> NAT gateways + ALBs cost roughly **$1–1.50 per hour** while they exist.
> Create an AWS Budget alert (e.g. $25/month) before step 1, and do
> [Teardown](#teardown) at the end of every practice session.

---

## 0. Prerequisites

| Tool | Version | Check |
|---|---|---|
| AWS CLI | v2 | `aws --version` |
| Terraform | ≥ 1.11 (S3 native locking, write-only args) | `terraform version` |
| kubectl | within 1 minor of the cluster (1.34) | `kubectl version --client` |
| Helm | 3.x | `helm version` |
| Docker | any recent | `docker version` (local dev and tests) |

- An AWS account and credentials with admin rights in your shell
  (`aws sts get-caller-identity` should work). IAM Identity Center (SSO) is
  better than long-lived IAM user keys.
- Your domain. Either its DNS is already a Route 53 hosted zone in this
  account, or you'll create one in step 2 and change the NS records at your
  registrar.

## 1. Run the app locally (free)

```bash
docker compose up -d          # PostgreSQL 16 on localhost:5432
./mvnw spring-boot:run        # or: mvn spring-boot:run
curl -i localhost:8080/api/hello
curl -X POST -H 'Content-Type: application/json' -d '{"name":"Sprocket"}' localhost:8080/api/items
curl localhost:8080/api/items
mvn verify                    # tests run against a real Postgres via Testcontainers
```

## 2. Bootstrap (once per AWS account)

Creates the state bucket (+ replica in us-west-2), GitHub's OIDC provider and
the four CI roles. Uses **local** state, kept on your machine.

```bash
cd infra/bootstrap
terraform init
terraform apply
terraform output            # note state_bucket and role_arns
```

> Keep `infra/bootstrap/terraform.tfstate` safe (it is git-ignored). Losing it
> isn't fatal (the resources still exist; you could `terraform import` them),
> but it's easier to keep it. Some teams migrate it into the bucket afterwards.

## 3. Global stack

```bash
export TF_VAR_state_bucket=$(terraform -chdir=infra/bootstrap output -raw state_bucket)

cd infra/live/global
$EDITOR terraform.tfvars    # set domain_name, and create_hosted_zone (see comments)
terraform init -backend-config="bucket=$TF_VAR_state_bucket"
terraform apply
```

If you set `create_hosted_zone = true`: copy the `name_servers` output into
your registrar's NS records **now**, and check it with
`dig NS yourdomain.com +short`. Step 4 issues a TLS certificate validated
through DNS, and it waits until this works.

## 4. Primary region (us-east-1), about 20–25 minutes

```bash
cd ../us-east-1
terraform init -backend-config="bucket=$TF_VAR_state_bucket"
terraform plan              # read it: VPC, EKS, node group, Aurora writer, ACM cert, SSM params
terraform apply
$(terraform output -raw kubeconfig_command)
kubectl get nodes
```

You (the identity that ran `apply`) become cluster admin via
`enable_cluster_creator_admin_permissions`. If CI creates the cluster instead,
pass your own ARN: `TF_VAR_cluster_admin_principal_arns='["arn:aws:iam::...:role/..."]'`.

## 5. Secondary region (us-west-2)

```bash
cd ../us-west-2
terraform init -backend-config="bucket=$TF_VAR_state_bucket"
terraform apply
```

The secondary Aurora cluster joins the global database and starts
replicating. Check it:

```bash
aws rds describe-global-clusters --global-cluster-identifier java-aks-demo \
  --query 'GlobalClusters[0].GlobalClusterMembers[].{arn:DBClusterArn,writer:IsWriter}'
```

## 6. VPC peering

```bash
cd ../peering
terraform init -backend-config="bucket=$TF_VAR_state_bucket"
terraform apply
```

## 7. Connect GitHub

**Repository variables** (Settings → Secrets and variables → Actions → *Variables*;
none of these are secret, so they're not stored as Secrets):

| Variable | Value |
|---|---|
| `TF_STATE_BUCKET` | `terraform -chdir=infra/bootstrap output -raw state_bucket` |
| `AWS_PLAN_ROLE_ARN` | from `terraform -chdir=infra/bootstrap output role_arns` |
| `AWS_APPLY_ROLE_ARN` | 〃 |
| `AWS_DEPLOY_ROLE_ARN` | 〃 |
| `AWS_DR_ROLE_ARN` | 〃 |

**Environments** (Settings → Environments). The names must match exactly:
the IAM trust policies check them.

| Environment | Used by | Suggested protection |
|---|---|---|
| `production` | deploy jobs (cd.yml → deploy-region.yml) | Deployment branches: `main` only. Optional: required reviewer (then you approve each region). |
| `production-infra` | `terraform apply` | Required reviewer (you). Branches: `main`. |
| `dr-drill` | dr-drill.yml | Required reviewer. |

**Branch protection** for `main` (Settings → Rules): require a pull request
and these status checks: `Build & test (unit + Postgres integration)`,
`Docker build & image scan`, `Helm lint & schema check`. Don't make the
Terraform checks required: that workflow only runs when `infra/**` changes,
and a required check that never runs blocks the PR forever.

## 8. First deploy

Merge this branch to `main` (or run **CD** from the Actions tab). The
pipeline tests, builds, scans and pushes the image, then for each region
installs the add-ons (load balancer controller, External Secrets,
metrics-server) and runs `helm upgrade --install`, then a smoke test.

Watch it from your terminal too:

```bash
kubectl -n java-aks-demo get pods,ingress,externalsecret -w
```

## 9. DNS failover (after the first deploy)

The ALBs now exist (created from the Ingress), so Route 53 can point at them.

```bash
cd infra/live/dns
terraform init -backend-config="bucket=$TF_VAR_state_bucket"
terraform apply
curl -i https://api.yourdomain.com/api/hello       # X-Served-By-Region: us-east-1
curl -i https://us-west-2.api.yourdomain.com/api/hello
```

Then set the repository variable
`TF_STACKS = ["global","us-east-1","us-west-2","peering","dns"]` so the
Terraform pipeline plans/applies the dns stack too.

## 10. Practise

- Change code → PR → watch CI → merge → watch CD roll out region by region.
- Change Terraform (e.g. node `max_size`) → PR → read the plan comment → merge → approve apply.
- Click "drift": change something in the AWS console, wait for the nightly
  run (or trigger the workflow manually) and watch it fail.
- Run the DR drills in [DR-RUNBOOK.md](DR-RUNBOOK.md).

---

## Teardown

Order matters. Things Kubernetes created (ALBs, their security groups) must
be deleted by Kubernetes **before** Terraform deletes the VPC, or the VPC
destroy hangs on "dependency violation".

```bash
export TF_VAR_state_bucket=...   # as before

# 1. DNS records and health checks
terraform -chdir=infra/live/dns destroy

# 2. App + add-ons in BOTH regions (deleting the Ingress deletes the ALB)
for r in us-east-1 us-west-2; do
  aws eks update-kubeconfig --region $r --name java-aks-demo-$r
  helm -n java-aks-demo uninstall java-aks-demo --wait
  kubectl wait --for=delete ingress/java-aks-demo -n java-aks-demo --timeout=5m || true
  helm -n kube-system uninstall aws-load-balancer-controller
done

# 3. Peering, then the SECONDARY region first (a global database's writer
#    can't be removed while a secondary is attached), then the primary
terraform -chdir=infra/live/peering destroy
terraform -chdir=infra/live/us-west-2 destroy
terraform -chdir=infra/live/us-east-1 destroy

# 4. Global (ECR repo, global cluster, secret, zone if Terraform created it)
terraform -chdir=infra/live/global destroy
```

That leaves only the bootstrap resources (S3 buckets + IAM roles, which cost
close to nothing), so next time you start at step 3. To remove those too,
empty both versioned buckets (console → Empty, or `aws s3api delete-objects`
over every version) and run `terraform -chdir=infra/bootstrap destroy`.

> If you did a DR switchover and us-west-2 is now the writer, switch back
> first (or destroy us-east-1 before us-west-2): the secondary, not the
> writer, must go first.

Also left behind on purpose: CloudWatch log groups (small cost), and KMS
keys in their 7-day pending-deletion window.
