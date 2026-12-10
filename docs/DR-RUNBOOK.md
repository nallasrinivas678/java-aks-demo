# DR runbook: what fails over, and what doesn't

**Scope decision:** the database is a single Amazon RDS for PostgreSQL
instance in us-east-1, with **no cross-region replica and no database
failover**. The app tier is the part that is multi-region.

Normal state: **us-east-1** serves all traffic and hosts the database.
**us-west-2** runs a small copy of the app (warm standby) that connects to the
same database over VPC peering.

## What each failure does

| Failure | What happens | Recovery |
|---|---|---|
| Pod or node crashes | Kubernetes restarts/reschedules it | Automatic, seconds |
| One AZ is lost | Nodes and pods are spread over 3 AZs; the app keeps serving. The DB survives **only if** `db_multi_az = true` (default `false` to save cost) | Automatic; DB is down until the AZ returns if not Multi-AZ |
| us-east-1's **EKS/ALB/app tier** fails, DB healthy | The Route 53 health check fails; DNS answers with us-west-2, which serves **real data** through peering | Automatic, about 1.5–3 min (see below) |
| The **database** fails (instance or AZ, no Multi-AZ) | Readiness fails everywhere, so both regions are unhealthy | Restore from an automated backup/snapshot in us-east-1 (manual, tens of minutes) |
| **All of us-east-1** is lost | The database is gone, so the standby is unready too: **outage** | Wait for the region, or rebuild (below). Backups live in us-east-1, so they are also unreachable |

That last row is the price of the scope choice. State it plainly in an
interview: *"I covered compute and traffic failover across regions; database
DR was a conscious non-goal, and here's how I'd add it."*

### How fast does traffic move?
health check interval (10 s) × failure threshold (3) ≈ 30 s to be marked
unhealthy, plus the DNS TTL (60 s, alias records), plus whatever clients and
resolvers cache. Expect roughly 1.5–3 minutes. The drill measures it.

## Drill: lose the primary app tier

Actions → **DR drill** → Run workflow. Needs the `dr-drill` Environment.

1. `status`: note the DB state, the Route 53 health, and the region that answers.
2. `simulate-outage`: scales the us-east-1 deployment to 0 and prints, every
   10 s, which region answers `https://api.<domain>/api/hello`
   (the `X-Served-By-Region` header). It ends with the measured time.
3. While it's running, from your laptop:
   ```bash
   while true; do curl -s -o /dev/null -D - https://api.<domain>/api/items | grep -i x-served; sleep 5; done
   curl -X POST -H 'Content-Type: application/json' -d '{"name":"written-from-standby"}' https://api.<domain>/api/items
   ```
   The write succeeds: the standby writes to the same RDS instance, with some added
   cross-region latency (compare timings with `curl -w '%{time_total}\n'`).
4. `restore`: brings us-east-1 back to 2 replicas. Traffic returns once its
   health check passes again.
5. Run **CD** (or re-run the last deploy) to reset the standby's HPA minimum to what's in Git.

Also try breaking things by hand and watching what happens:
`kubectl -n java-aks-demo scale deploy/java-aks-demo --replicas=0` in us-east-1;
or stop the RDS instance (`aws rds stop-db-instance ...`) and see that **both**
regions go unready, which shows exactly why a single database is the weak point.

## If us-east-1 is gone: Terraform without it

All Terraform state is in the us-east-1 bucket, replicated to
`java-aks-demo-tfstate-<acct>-replica` in us-west-2. To manage the standby
without any us-east-1 API:

```bash
cd infra/live/us-west-2
terraform init -reconfigure \
  -backend-config="bucket=java-aks-demo-tfstate-<acct>-replica" \
  -backend-config="region=us-west-2"
TF_VAR_state_bucket=java-aks-demo-tfstate-<acct>-replica terraform plan
```

(The remote-state data source in code still says `region = "us-east-1"`;
making that a variable is a good "what would you improve" answer.)

## How you would add database DR later (talking points)

| Option | RPO | RTO | Notes |
|---|---|---|---|
| Cross-region **automated backup replication** (`aws_db_instance_automated_backups_replication`) | ~5 min–hours | 30–60+ min | Cheapest. Restore a new instance in us-west-2 from the replicated backup and repoint the app (`db_host`) |
| Cross-region **read replica**, promoted on failure | seconds | ~5–15 min | Replica instance runs continuously. Promotion is manual and the old primary can't just rejoin |
| **Aurora Global Database** (what the first version of this repo had) | ~1 s | ~1–2 min | Managed switchover/failover and a global writer endpoint; the most expensive and the most standard answer |
| `db_multi_az = true` | 0 | 1–2 min | Different problem: AZ failure inside one region, not region failure |

## Measured results

| Date | Drill | Traffic moved after | Notes |
|---|---|---|---|
| | simulate-outage | | |
