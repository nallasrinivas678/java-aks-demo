# DR runbook: region failover for java-aks-demo

Normal state: **us-east-1** serves all traffic and holds the Aurora writer;
**us-west-2** runs a small copy of the app and a read-only Aurora replica.

All drills run from **Actions → DR drill → Run workflow** (or the equivalent
CLI commands shown below). Record the timings it prints in the table at the
bottom: real numbers are the best interview material.

## What fails over, and how

| Layer | Mechanism | Automatic? | Typical time |
|---|---|---|---|
| Traffic | Route 53 failover records + health checks on `/actuator/health/readiness` | Yes | ~30 s to detect (10 s × 3) + DNS TTL (60 s) + client caching |
| Database | Aurora Global Database switchover / failover | **No** (deliberately: a human decides to accept possible data loss) | 1–2 min (switchover can take longer while it syncs) |
| App capacity | HPA scales on CPU; the drill also raises `minReplicas` | Yes / scripted | 1–2 min (pod start + ALB registration) |
| Images | ECR replication: images already in us-west-2 | n/a | 0 |
| Secrets | Secrets Manager replica in us-west-2 | n/a | 0 |

**Why does the standby region's health depend on the database?** Readiness
includes a DB check, and both regions connect through the Aurora *global
writer endpoint* (over VPC peering). If us-east-1 is truly gone, the writer
is gone too, so us-west-2 stays "unready" until you fail the database over.
Route 53 then answers with whichever region becomes healthy. That's why the
DB failover step is on the critical path of the RTO, and why some teams
automate it (CloudWatch alarm → Lambda → `failover-global-cluster`), which
trades speed for the risk of failing over on a false alarm.

## Drill 1: planned switchover (no data loss)

Use for: region maintenance, or practising the "boring" path.

1. `action = status`: note the writer and which region answers.
2. `action = switchover`, `target_region = us-west-2`.
   Aurora waits for the replica to fully catch up, then swaps roles: RPO = 0.
   CLI equivalent:
   ```bash
   aws rds switchover-global-cluster --global-cluster-identifier java-aks-demo \
     --target-db-cluster-identifier arn:aws:rds:us-west-2:<acct>:cluster:java-aks-demo-us-west-2
   ```
3. `action = status` again. The writer is now us-west-2. Traffic is still
   served by us-east-1 (it's healthy), whose pods now write to us-west-2 over
   peering: notice the extra latency on `POST /api/items`.
4. To move traffic as well: `action = simulate-outage`, `target_region = us-west-2`.
5. Switch back: `switchover` → `us-east-1`, then `restore` (`target_region = us-west-2`,
   which scales us-east-1 back up).

## Drill 2: unplanned regional failure

Use for: "us-east-1 is down, go!"

1. `action = simulate-outage`, `target_region = us-west-2`
   → us-east-1's app goes to 0 pods, its health check fails.
   (The DB writer is still in us-east-1, so us-west-2 stays healthy here;
   in a real outage it wouldn't, which is why step 2 matters.)
2. `action = failover`, `target_region = us-west-2`
   → promotes us-west-2 with `--allow-data-loss`. RPO = the replication lag
   at that moment (check the `AuroraGlobalDBReplicationLag` CloudWatch metric
   just before).
3. `action = status` → writer us-west-2, traffic served by us-west-2.
   `POST /api/items` works.
4. Fail back once "us-east-1 is healthy again":
   - After a *failover*, Aurora tries to rebuild the old primary as a
     secondary once its region is reachable again. Check `status` until it
     shows as a member in sync (if it doesn't come back, re-run
     `terraform apply` for that region to recreate its cluster as a secondary).
   - `switchover` → `us-east-1` (planned, no data loss this time).
   - `restore` with `target_region = us-west-2` to bring the us-east-1 app back.

## After any drill

- Run **CD** (or re-run the last deploy) to reset HPA settings to what's in Git.
- `terraform plan` in us-east-1 and us-west-2 should show **no changes**:
  the `ignore_changes` on the Aurora clusters exists exactly so that a
  writer change isn't seen as drift that Terraform tries to "fix".

## If the primary region is down, how do I run Terraform?

All state lives in the us-east-1 bucket, replicated to
`java-aks-demo-tfstate-<acct>-replica` in us-west-2. Point the us-west-2
stack at the replica (it doesn't need any us-east-1 API):

```bash
cd infra/live/us-west-2
terraform init -reconfigure \
  -backend-config="bucket=java-aks-demo-tfstate-<acct>-replica" \
  -backend-config="region=us-west-2"
TF_VAR_state_bucket=java-aks-demo-tfstate-<acct>-replica terraform plan
```

(The remote-state data source still says `region = "us-east-1"` in code;
for a real event you'd make that a variable too. A good "what would you
improve" answer.)

## Measured results

| Date | Drill | Traffic moved after | DB writer moved after | Data lost | Notes |
|---|---|---|---|---|---|
| | switchover | | | 0 | |
| | outage + failover | | | | |
