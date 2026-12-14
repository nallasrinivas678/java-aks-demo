# Troubleshooting: how to reach and inspect every resource

Resources are named `java-aks-demo-<region>` unless noted. Set these once per shell:

```bash
export PROJECT=java-aks-demo
export PRIMARY=us-east-1 STANDBY=us-west-2
export R=$PRIMARY                      # the region you're looking at right now
export NS=java-aks-demo                # Kubernetes namespace of the app
export ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
export STATE_BUCKET=$PROJECT-tfstate-$ACCOUNT
```

Add `--region $R` to AWS commands (or `export AWS_REGION=$R`). Every command
below is read-only unless it says otherwise. The DB is private, so it is only
reachable from inside the VPC (see §10).

## 0. Start here

```bash
aws sts get-caller-identity                       # which identity am I?
aws configure list; aws configure list-profiles   # which profile/region?
aws eks update-kubeconfig --region $R --name $PROJECT-$R   # point kubectl at a cluster
kubectl config current-context
kubectl auth whoami                               # who does the cluster think I am?
```

| Symptom | Go to |
|---|---|
| Workflow failed | §1 |
| `AccessDenied` / can't assume role | §2 |
| Terraform: lock error / state confusion | §3 |
| `ImagePullBackOff` | §4, §7 |
| Pod `Pending` | §7 (`describe pod`), §6 (nodes) |
| Pod not Ready / `CrashLoopBackOff` | §7 (logs), §10 (DB reachable?) |
| Ingress has no address, ALB 502/503/504 | §8 |
| `ExternalSecret` not Ready, `DB_PASSWORD` missing | §9 |
| Cert "pending validation", HTTPS error | §12 |
| `api.<domain>` doesn't resolve / wrong region | §13 |
| `kubectl` says Unauthorized | §6 (access entries) |

## 1. GitHub Actions (needs the `gh` CLI)

```bash
gh run list --limit 10
gh run view <run-id> --log-failed                # only the failing steps
gh run watch <run-id>
gh workflow run "DR drill" -f action=status
gh variable list                                  # TF_STATE_BUCKET, AWS_*_ROLE_ARN
gh api repos/{owner}/{repo}/environments --jq '.environments[].name'   # production, production-infra, dr-drill
```

## 2. IAM and GitHub OIDC

```bash
aws iam list-open-id-connect-providers
aws iam list-roles --query "Roles[?starts_with(RoleName,'$PROJECT-gh-')].RoleName"

# Who may assume the deploy role? (check the `sub` conditions match your branch/environment)
aws iam get-role --role-name $PROJECT-gh-deploy --query Role.AssumeRolePolicyDocument
aws iam list-attached-role-policies --role-name $PROJECT-gh-deploy
aws iam list-role-policies --role-name $PROJECT-gh-deploy                    # inline policies
aws iam get-role-policy --role-name $PROJECT-gh-deploy --policy-name <name from above>

# Failed assumptions show up in CloudTrail (in us-east-1)
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=AssumeRoleWithWebIdentity \
  --max-results 10 --query 'Events[].CloudTrailEvent' --output text
```

"Not authorized to perform sts:AssumeRoleWithWebIdentity" almost always means
the `sub` didn't match: a job without `environment:`, a different branch, or
a fork. In the failing job, `permissions: id-token: write` must be present.

## 3. Terraform state (S3)

```bash
aws s3 ls s3://$STATE_BUCKET/ --recursive               # one state object per stack (+ .tflock while running)
aws s3api list-object-versions --bucket $STATE_BUCKET --prefix us-east-1/terraform.tfstate \
  --query 'Versions[].[VersionId,LastModified,Size]' --output table      # history: recover an older state
aws s3 ls s3://$PROJECT-tfstate-$ACCOUNT-replica/ --recursive --region $STANDBY   # the replica

cd infra/live/us-east-1
terraform init -backend-config="bucket=$STATE_BUCKET"
terraform state list
terraform state show 'module.region.aws_db_instance.this[0]'
terraform output
terraform plan                                           # empty plan = no drift

terraform force-unlock <LOCK_ID>        # WRITES: only if a crashed run left a stale lock (the ID is in the error)
```

## 4. ECR (images)

```bash
aws ecr describe-repositories --repository-names $PROJECT
aws ecr describe-images --repository-name $PROJECT --query 'sort_by(imageDetails,&imagePushedAt)[-5:].[imageTags[0],imagePushedAt,imageScanStatus.status]' --output table
aws ecr describe-image-scan-findings --repository-name $PROJECT --image-id imageTag=<sha> --query imageScanFindings.findingSeverityCounts
aws ecr describe-registry --query replicationConfiguration                 # replication rule -> us-west-2
aws ecr describe-images --repository-name $PROJECT --region $STANDBY --query 'imageDetails[].imageTags'   # was it replicated?

aws ecr get-login-password --region $R | docker login --username AWS --password-stdin $ACCOUNT.dkr.ecr.$R.amazonaws.com
docker pull $ACCOUNT.dkr.ecr.$R.amazonaws.com/$PROJECT:<sha>
```

`ImagePullBackOff` with `not found`: that tag isn't in *this region's* repository yet
(replication takes seconds to a minute) or the tag is wrong.

## 5. Network (VPC, subnets, NAT, peering)

```bash
VPC=$(aws ssm get-parameter --region $R --name /$PROJECT/$R/vpc_id --query Parameter.Value --output text)
aws ec2 describe-vpcs --vpc-ids $VPC --query 'Vpcs[0].CidrBlock'
aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC \
  --query 'Subnets[].[Tags[?Key==`Name`]|[0].Value,CidrBlock,AvailabilityZone]' --output table
aws ec2 describe-nat-gateways --filter Name=vpc-id,Values=$VPC --query 'NatGateways[].[NatGatewayId,State]'
aws ec2 describe-route-tables --filters Name=vpc-id,Values=$VPC \
  --query 'RouteTables[].Routes[].[DestinationCidrBlock,GatewayId,NatGatewayId,VpcPeeringConnectionId]' --output table

# Peering must be "active", and each private route table must route the other VPC's CIDR to it
aws ec2 describe-vpc-peering-connections --region $PRIMARY --query 'VpcPeeringConnections[].[VpcPeeringConnectionId,Status.Code]'
aws ec2 describe-security-groups --filters Name=vpc-id,Values=$VPC --query 'SecurityGroups[].[GroupId,GroupName]' --output table
```

## 6. EKS cluster, nodes, add-ons, access

```bash
aws eks describe-cluster --region $R --name $PROJECT-$R --query 'cluster.[status,version,endpoint,resourcesVpcConfig.endpointPublicAccess]'
aws eks list-nodegroups --region $R --cluster-name $PROJECT-$R
aws eks describe-nodegroup --region $R --cluster-name $PROJECT-$R --nodegroup-name <name> --query 'nodegroup.[status,scalingConfig,health.issues]'
aws eks list-addons --region $R --cluster-name $PROJECT-$R
aws eks describe-addon --region $R --cluster-name $PROJECT-$R --addon-name vpc-cni --query 'addon.[status,addonVersion,health]'

# Who is allowed into the cluster? (kubectl "Unauthorized" = your principal is missing here)
aws eks list-access-entries --region $R --cluster-name $PROJECT-$R
aws eks list-associated-access-policies --region $R --cluster-name $PROJECT-$R --principal-arn <arn>

# Pod Identity: ServiceAccount -> IAM role (LB controller, External Secrets)
aws eks list-pod-identity-associations --region $R --cluster-name $PROJECT-$R

# Control-plane logs (audit, api, authenticator)
aws logs tail /aws/eks/$PROJECT-$R/cluster --region $R --since 30m

kubectl get nodes -o wide
kubectl describe node <node>                # capacity, allocatable, conditions, pods on it
kubectl top nodes                           # needs metrics-server
kubectl get pods -A                         # system pods: coredns, aws-node, kube-proxy, controllers
```

## 7. Kubernetes workloads and Helm

```bash
kubectl -n $NS get deploy,rs,pods,svc,ingress,hpa,pdb,externalsecret -o wide
kubectl -n $NS describe pod <pod>           # Events at the bottom explain Pending/ImagePull/probe failures
kubectl -n $NS logs deploy/$PROJECT --tail=100 -f
kubectl -n $NS logs <pod> --previous        # the crashed container's last logs
kubectl -n $NS get events --sort-by=.lastTimestamp | tail -20
kubectl -n $NS rollout status deploy/$PROJECT
kubectl -n $NS rollout history deploy/$PROJECT
kubectl -n $NS rollout undo deploy/$PROJECT           # WRITES: manual rollback
kubectl -n $NS top pods
kubectl -n $NS get pod <pod> -o jsonpath='{.spec.containers[0].image}{"\n"}'

# Talk to the app directly, bypassing ALB and DNS
kubectl -n $NS port-forward deploy/$PROJECT 8080:8080 &
curl -s localhost:8080/actuator/health/readiness; curl -s localhost:8080/actuator/health | head -c 400
curl -si localhost:8080/api/items

# Helm
helm -n $NS list
helm -n $NS status $PROJECT
helm -n $NS get values $PROJECT --all
helm -n $NS history $PROJECT
helm -n $NS rollback $PROJECT <revision>               # WRITES
helm template $PROJECT deploy/helm/$PROJECT -f deploy/helm/$PROJECT/values-$R.yaml \
  --set image.repository=x,image.tag=y,db.host=h,ingress.certificateArn=a        # render locally
```

## 8. Ingress and the Application Load Balancer

```bash
kubectl -n $NS describe ingress $PROJECT            # look for events like "Successfully reconciled" or subnet/cert errors
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100
kubectl -n kube-system get deploy aws-load-balancer-controller

aws elbv2 describe-load-balancers --region $R --names $PROJECT \
  --query 'LoadBalancers[0].[DNSName,State.Code,Scheme]'
LB=$(aws elbv2 describe-load-balancers --region $R --names $PROJECT --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 describe-listeners --region $R --load-balancer-arn $LB --query 'Listeners[].[Port,Protocol]'
TG=$(aws elbv2 describe-target-groups --region $R --load-balancer-arn $LB --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 describe-target-health --region $R --target-group-arn $TG \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table

# Hit this region's ALB with the real hostname (valid TLS), bypassing Route 53
HOST=$(aws ssm get-parameter --region $R --name /$PROJECT/$R/app_hostname --query Parameter.Value --output text)
ALB=$(kubectl -n $NS get ingress $PROJECT -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
curl -si --connect-to $HOST:443:$ALB:443 https://$HOST/api/hello
```

`502/503`: no healthy targets. Check target health reasons, then pod readiness
(usually the DB, §10). `Ingress` has no address: read the controller logs
(missing subnet tags, bad certificate ARN, no Pod Identity role).

## 9. Secrets: Secrets Manager, External Secrets, Kubernetes Secret

```bash
aws secretsmanager describe-secret --region $R --secret-id $PROJECT/db-credentials \
  --query '[Name,ReplicationStatus,LastChangedDate]'
aws secretsmanager list-secrets --region $STANDBY --query "SecretList[?starts_with(Name,'$PROJECT')].Name"   # the replica
# Username only (the password is removed by jq). Without the jq filter this prints the password in clear text:
aws secretsmanager get-secret-value --region $R --secret-id $PROJECT/db-credentials --query SecretString --output text | jq 'del(.password)'   # username only (password removed)

kubectl -n $NS get externalsecret,secretstore
kubectl -n $NS describe externalsecret $PROJECT-db          # Status/Events: AccessDenied = Pod Identity or IAM problem
kubectl -n external-secrets logs deploy/external-secrets --tail=100
kubectl -n $NS get secret $PROJECT-db -o jsonpath='{.data}' | jq 'keys'    # keys exist? (username, password)
kubectl -n $NS annotate externalsecret $PROJECT-db force-sync=$(date +%s) --overwrite   # WRITES: refresh now
kubectl -n $NS exec deploy/$PROJECT -- printenv DB_URL DB_USERNAME        # (not the password)
```

## 10. RDS PostgreSQL

```bash
DBID=$PROJECT-$PRIMARY
aws rds describe-db-instances --region $PRIMARY --db-instance-identifier $DBID \
  --query 'DBInstances[0].[DBInstanceStatus,DBInstanceClass,EngineVersion,MultiAZ,Endpoint.Address,PubliclyAccessible]'
aws rds describe-events --region $PRIMARY --source-type db-instance --source-identifier $DBID --duration 1440 --query 'Events[].[Date,Message]' --output table
aws rds describe-db-instances --region $PRIMARY --db-instance-identifier $DBID --query 'DBInstances[0].VpcSecurityGroups[].VpcSecurityGroupId'
aws ec2 describe-security-groups --region $PRIMARY --group-ids <sg-id from above> --query 'SecurityGroups[0].IpPermissions'   # 5432 from node SG + standby VPC CIDR

# Logs and metrics
aws logs tail /aws/rds/instance/$DBID/postgresql --region $PRIMARY --since 1h
aws cloudwatch get-metric-statistics --region $PRIMARY --namespace AWS/RDS --metric-name DatabaseConnections \
  --dimensions Name=DBInstanceIdentifier,Value=$DBID --start-time $(date -u -d '-1 hour' +%FT%TZ) --end-time $(date -u +%FT%TZ) \
  --period 300 --statistics Maximum --query 'Datapoints[].[Timestamp,Maximum]' --output table
aws rds describe-db-snapshots --region $PRIMARY --db-instance-identifier $DBID --query 'DBSnapshots[].[DBSnapshotIdentifier,SnapshotCreateTime,Status]'

# Connect with psql from inside the cluster (the DB has no public address).
# Run from the region you want to test: use R=$PRIMARY or R=$STANDBY and the matching kubeconfig.
export DB_HOST=$(aws ssm get-parameter --region $PRIMARY --name /$PROJECT/$PRIMARY/db_host --query Parameter.Value --output text)
export PGPASSWORD=$(kubectl -n $NS get secret $PROJECT-db -o jsonpath='{.data.password}' | base64 -d)
kubectl -n $NS run psql --rm -it --restart=Never --image=postgres:16-alpine --env PGPASSWORD="$PGPASSWORD" \
  -- psql -h "$DB_HOST" -U app -d items
#   \dt                                   tables
#   select * from flyway_schema_history;  which migrations ran
#   select * from items order by id;
#   \conninfo
# Just test the network path (works from either region; times out = routing or security group):
kubectl -n $NS run nc --rm -it --restart=Never --image=busybox -- nc -zv -w 5 "$DB_HOST" 5432
```

`unset PGPASSWORD` afterwards. If the standby can't reach the DB but us-east-1
can: check peering is `active`, both route tables have the other CIDR, and the
DB security group allows the standby VPC CIDR on 5432.

## 11. SSM parameters (the Terraform → pipeline contract)

```bash
aws ssm get-parameters-by-path --region $R --path /$PROJECT/$R --query 'Parameters[].[Name,Value]' --output table
aws ssm get-parameter --region $PRIMARY --name /$PROJECT/$PRIMARY/db_host --query Parameter.Value --output text
```

## 12. ACM certificate

```bash
aws acm list-certificates --region $R --query 'CertificateSummaryList[].[DomainName,Status,CertificateArn]' --output table
aws acm describe-certificate --region $R --certificate-arn $(aws ssm get-parameter --region $R --name /$PROJECT/$R/certificate_arn --query Parameter.Value --output text) \
  --query 'Certificate.[Status,DomainValidationOptions[0].ResourceRecord]'
openssl s_client -connect $HOST:443 -servername $HOST </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates
```

`PENDING_VALIDATION`: the CNAME is in Route 53 but the public DNS doesn't
reach that zone. Check `dig NS <domain> +short` against the zone's name servers.

## 13. Route 53 and DNS

```bash
ZONE=$(aws route53 list-hosted-zones-by-name --dns-name <yourdomain.com> --query 'HostedZones[0].Id' --output text)
aws route53 list-resource-record-sets --hosted-zone-id $ZONE --query "ResourceRecordSets[?Name=='api.<yourdomain.com>.']"
aws route53 get-hosted-zone --id $ZONE --query DelegationSet.NameServers
aws route53 list-health-checks --query 'HealthChecks[].[Id,HealthCheckConfig.FullyQualifiedDomainName,HealthCheckConfig.ResourcePath]' --output table
aws route53 get-health-check-status --health-check-id <id> --query 'HealthCheckObservations[].[Region,StatusReport.Status]' --output table

dig NS <yourdomain.com> +short            # must match the zone's name servers
dig api.<yourdomain.com> +short           # the ALB IPs that are currently answered
curl -si https://api.<yourdomain.com>/api/hello | grep -i -e HTTP -e x-served-by-region
curl -si https://us-west-2.api.<yourdomain.com>/api/hello | grep -i x-served-by-region    # test one region directly
```

## 14. Everything the stacks created, at a glance

```bash
# by tag (all stacks set Project=java-aks-demo)
aws resourcegroupstaggingapi get-resources --region $R --tag-filters Key=Project,Values=$PROJECT \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | sort

# cost surprises: what's billing?
aws ce get-cost-and-usage --time-period Start=$(date -u -d '-7 days' +%F),End=$(date -u +%F) --granularity DAILY \
  --metrics UnblendedCost --group-by Type=DIMENSION,Key=SERVICE --query 'ResultsByTime[-1].Groups[].[Keys[0],Metrics.UnblendedCost.Amount]' --output table
```
