# recipe-book on GCP: k3s, self-hosted MySQL, ClickHouse

CSS4005 Cloud Infrastructure Construction, final project. Tokhtarov Daulet.

A small recipe service (FastAPI app from the course template: each item is a recipe, attachments are recipe cards or photos) and the platform around it. Everything is built by Terraform in one GCP project. Every resource carries the prefix `ci-daulet-tokhtarov-8413` and the label `project=ci-daulet-tokhtarov-8413`.

![architecture](docs/architecture.png)

## What runs where

| Part | How |
|---|---|
| Network | VPC `10.158.0.0/16`, subnets public `10.158.0.0/20`, app `10.158.16.0/20`, db `10.158.32.0/20`, zones europe-west1-b and -c, one Cloud NAT, no public IPs on VMs |
| Firewall | VPC rules chained by service account (LB ranges -> nodes:30080, nodes -> db:3306/8123, db <-> db:3306, IAP -> :22) plus a deny-by-default network firewall policy on the db subnet |
| Cluster | k3s server VM + regional MIG of Spot agents (min 2, max 3), autoscaler at 60 % CPU, HPA at 60 % CPU |
| Entry | Global external Application LB, HTTPS with a managed cert on `<ip>.nip.io`, health check `/readyz` through Traefik NodePort 30080 |
| Database | MySQL 8 primary (zone b) and GTID replica (zone c) on VMs, ClickHouse on a VM, all in the db subnet |
| Backups | hourly disk snapshots (30 days), mysqldump every 6 h, binlogs every 5 min to the bucket |
| Secrets | Secret Manager, read at boot by VMs and at deploy time by `deploy/deploy.sh`; CI never sees them |
| CI/CD | GitHub Actions: ruff, pytest, gitleaks, terraform fmt/validate, shellcheck, Trivy config + image, push by git SHA, deploy over IAP SSH, rollback workflow |
| Observability | Ops Agent on every VM (host + MySQL metrics, pod JSON logs), Cloud Monitoring dashboard and 6 alerts, in-cluster Prometheus + Grafana for app RED, pods and HPA |

## Repository

```
app/                     the service (template app + signed URLs, symbol-optional password policy, LB trace id as request_id)
infra/                   Terraform root: main.tf, variables.tf, terraform.tfvars (variant, no secrets)
  modules/network        VPC, subnets, NAT, firewall rules, db firewall policy
  modules/iam            service accounts, least-privilege bindings, Workload Identity Federation
  modules/secrets        random passwords -> Secret Manager
  modules/storage        bucket with lifecycle, Artifact Registry
  modules/database       MySQL primary/replica, ClickHouse, data disks, snapshot policy, private DNS
  modules/cluster        k3s server, agent template, regional MIG, autoscaler
  modules/lb             global ALB, certificates, health check
  modules/monitoring     alerts, uptime check, dashboard, budget
  templates/             startup scripts for every VM role
k8s/app/app.yaml         Namespace, ConfigMap, Deployment, Service, Ingress, HPA, PDB
k8s/monitoring/          Prometheus, kube-state-metrics, Grafana + dashboard
deploy/deploy.sh         runs on the k3s server: builds the Secret, applies, waits, rolls back on failure
scripts/                 bootstrap, evidence collection, drills, probe
loadtest/spike.js        k6 spike scenario
docs/adr/                architecture decision records
REPORT.md                the report
```

## Deploy from zero

All commands run in Cloud Shell (it has terraform, gcloud and docker).

```bash
git clone https://github.com/<me>/<repo>.git && cd <repo>
# set alert_email and github_repo in infra/terraform.tfvars, then:
bash scripts/bootstrap.sh <gcp-project-id>      # APIs, state bucket, terraform init + apply
bash scripts/github-vars.sh                     # prints the GitHub Actions variables to set
git commit --allow-empty -m "first deploy" && git push   # CI builds, pushes and deploys
```

The first apply takes about 10 minutes. VMs keep configuring themselves for another 5 to 10 minutes (packages, k3s join, MySQL replication). The managed certificate needs up to an hour; until then use `https://<lb-ip>` and accept the warning.

## Operating it

| Task | Command |
|---|---|
| Collect evidence for the report | `bash scripts/evidence.sh` |
| Measure user impact during a drill | `bash scripts/probe.sh 900` |
| Zone failure drill | `bash scripts/drill-zone.sh europe-west1-b` |
| DB failover drill | `bash scripts/drill-db-failover.sh` |
| Restore test | `bash scripts/drill-restore.sh` |
| Prove the DB is not reachable | `bash scripts/test-db-isolation.sh` |
| Load test | `docker run --rm -i -e TARGET=https://<lb-ip> grafana/k6 run - < loadtest/spike.js` |
| Grafana | `gcloud compute ssh <server> --tunnel-through-iap -- -L 3000:localhost:3000 'sudo k3s kubectl -n monitoring port-forward svc/grafana 3000:3000'` |
| Rollback | Actions > rollback > Run workflow (empty = previous revision) |
| Teardown | `terraform -chdir=infra destroy` |

### After the failover drill

The old primary is stopped and the replica is now the writable primary. `bash scripts/db-switchback.sh` does everything below in one go: starts the old primary read-only, checks for errant GTIDs and reseeds it from the new primary if needed, makes it a replica, then does a planned switchover back so the roles match Terraform. By hand:

```bash
gcloud compute instances start ci-daulet-tokhtarov-8413-mysql-primary --zone europe-west1-b
gcloud compute ssh ci-daulet-tokhtarov-8413-mysql-primary --zone europe-west1-b --tunnel-through-iap -- \
  "sudo mysql -e \"SET PERSIST super_read_only=ON; CHANGE REPLICATION SOURCE TO SOURCE_HOST='<replica-ip>', SOURCE_USER='repl', SOURCE_PASSWORD='\$(sudo cat /etc/mysql/platform-secrets/repl)', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;\""
```

If the old primary has transactions the new one never got, replication stops with a GTID error. Then rebuild it from scratch: `terraform -chdir=infra apply -replace='module.database.google_compute_disk.mysql_data["primary"]' -replace='module.database.google_compute_instance.mysql["primary"]'` and run the same CHANGE REPLICATION SOURCE.

## Lessons learned

- Promote only after fencing. The failover drill stopped the primary with `--async` and promoted the replica 6 s later; the old primary kept taking writes for another 30 s, and 13 acknowledged inserts were lost. Wait for `TERMINATED` (or firewall port 3306) before `STOP REPLICA`.
- Ubuntu's `mysqld.cnf` is read after `99-*.cnf` files in `mysql.conf.d`, so its `bind-address = 127.0.0.1` wins unless it is commented out.

- A trial project cannot raise its 12 vCPU quota, and every e2 shared-core VM counts as 2 vCPU. The agent machine type was chosen by quota first, price second.
- MySQL `super_read_only` also blocks `INSTALL COMPONENT`, so the replica has to lift it for one statement.
- With `whenUnsatisfiable: DoNotSchedule`, cordoned nodes still count as a zone unless `nodeTaintsPolicy: Honor` is set. Without it, pods would stay Pending during the zone drill until the dead nodes are deleted.
- Google's LB already sends a trace id in `X-Cloud-Trace-Context` and logs it. Reusing it as the app's request_id gave LB-to-app log correlation for free.
