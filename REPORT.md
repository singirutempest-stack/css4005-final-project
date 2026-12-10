# CSS4005 Final Project Report: recipe-book platform

## 0. Cover

| | |
|---|---|
| Student | Tokhtarov Daulet, ID: TODO |
| Course / stream | CSS4005, ENG-2 |
| Track | GCP (own project, trial credits) |
| Region and zones | europe-west1, zones europe-west1-b and europe-west1-c |
| Repository | https://github.com/singirutempest-stack/css4005-final-project |
| Demo video | none, the platform stays up until the defense |
| Submission date | 11 December 2026 |

## 1. Variant applied

| Field | My value | Where it is applied (file / screenshot) |
|---|---|---|
| theme | Recipe book | `k8s/app/app.yaml` ConfigMap `APP_NAME=recipe-book`; items are recipes; screenshot 5 |
| resource_prefix | ci-daulet-tokhtarov-8413 | `infra/terraform.tfvars` `prefix`; every resource name; label `project` in `infra/versions.tf` `default_labels`; evidence/instances.txt |
| vpc_cidr | 10.158.0.0/16 | `infra/terraform.tfvars`; subnets from `cidrsubnet()` in `infra/main.tf`; evidence/subnets.txt |
| traffic_pattern | spiky | `infra/modules/cluster/main.tf` autoscaler (CPU target, slow scale-in); HPA `behavior` in `k8s/app/app.yaml`; `loadtest/spike.js` |
| rpo | 15 min | binlog upload every 5 min, `infra/templates/mysql.sh.tftpl` section 7; failover result in section 7 |
| rto | 30 min | `scripts/drill-db-failover.sh`, `scripts/drill-restore.sh`; timings in section 7 |
| monthly_budget_usd | 40 | `google_billing_budget.cap` in `infra/modules/monitoring/main.tf`; screenshot 23 |
| db_engine | mysql | MySQL 8.0 on VMs, `infra/modules/database`, `infra/templates/mysql.sh.tftpl` |
| clickhouse_required | yes | `google_compute_instance.clickhouse`, `infra/templates/clickhouse.sh.tftpl`, `CLICKHOUSE_URL` built in `deploy/deploy.sh` |
| cluster | k3s-on-autoscaled-vms | `infra/modules/cluster`: k3s server and a regional MIG of agents with autoscaler |
| hpa_cpu_target | 60 | `k8s/app/app.yaml` HPA `averageUtilization: 60`; node autoscaler target 0.6; evidence/k8s-hpa.txt |
| password_min_length | 14 | MySQL `validate_password.length=14`; app `PASSWORD_MIN_LENGTH=14`; generated passwords are 24 chars; `tests/test_policy.py` |
| password_require_symbol | no | MySQL `special_char_count=0`; app `PASSWORD_REQUIRE_SYMBOL=false`; `random_password special=false` |
| alert_cpu_pct | 80 | `google_monitoring_alert_policy.cpu` threshold 0.8 |
| alert_5xx_per_min | 10 | `google_monitoring_alert_policy.lb_5xx` threshold 10 per 60 s |
| backup_retention_days | 30 | snapshot policy `max_retention_days = 30`; bucket lifecycle deletes `backups/` after 30 days |

## 2. Architecture

### 2.1 Diagram

![architecture](docs/architecture.png)

Source: `docs/architecture.dot`. Requests go Users -> global ALB (HTTPS) -> MIG agents on NodePort 30080 (Traefik) -> recipe-book pods -> `mysql.db.internal` (primary) and `clickhouse.db.internal`. Attachments are stored in the GCS bucket under `items/`, backups under `backups/`.

### 2.2 Shared responsibility

Google runs the data centers, hosts, hypervisor and the network between zones, and the managed parts I use: the global LB, Cloud NAT, Cloud DNS, Secret Manager, Artifact Registry, Monitoring and Logging. It also encrypts disks at rest and keeps buckets and snapshots durable.

I own everything inside the VMs and the project: Ubuntu and its patches (unattended-upgrades), k3s upgrades, firewall rules, IAM, secrets and their rotation, the container image and its CVEs, the manifests, TLS settings on the LB, alert thresholds and cost.

Self-hosting MySQL moves a lot of work to me. Cloud SQL would patch MySQL, take backups, keep binlogs for point-in-time recovery and fail over to a standby by itself. Here I install MySQL from a startup script, schedule dumps and binlog uploads, set up replication, write the failover script and test the restore. If the backup timer stops, nobody else will notice, so I have to monitor it too.

### 2.3 Architecture Decision Records

Each ADR has context, decision, alternatives and consequences.

- [ADR-001 One Cloud NAT for both zones](docs/adr/001-single-cloud-nat.md)
- [ADR-002 MySQL async GTID replication, binlogs every 5 min, manual DNS failover](docs/adr/002-mysql-replication-and-backups.md)
- [ADR-003 k3s server + regional MIG of Spot agents, Traefik NodePort behind a global ALB](docs/adr/003-k3s-on-autoscaled-vms.md)
- [ADR-004 Managed certificate on nip.io, self-signed for the bare IP](docs/adr/004-tls.md)
- [ADR-005 GCP track, and CI deploys over IAP SSH](docs/adr/005-gcp-track-and-ci-access.md)

## 3. Networking

### Subnet plan

GCP subnets are regional, so each tier is one subnet across both zones. The zone column shows where the VMs are.

| Tier | Zone | CIDR | Route table / route |
|---|---|---|---|
| public | b and c (regional) | 10.158.0.0/20 | VPC default route 0.0.0.0/0 to the internet gateway; no Cloud NAT; no VMs (the ALB runs on Google front ends) |
| app | b: k3s server, 1 agent; c: 1 agent | 10.158.16.0/20 | subnet routes; internet egress only through Cloud NAT (no external IPs); Private Google Access on |
| db | b: MySQL primary, ClickHouse; c: MySQL replica | 10.158.32.0/20 | subnet routes; egress through Cloud NAT; Private Google Access on |

Evidence: evidence/subnets.txt, evidence/routes.txt, evidence/nat.txt.

### Firewall rules

| Rule | Source | Port | Why |
|---|---|---|---|
| allow-lb-to-app | 130.211.0.0/22, 35.191.0.0/16 (Google LB and health checks) -> node SA | tcp 30080, 10250 | LB traffic and `/readyz` checks to Traefik; TCP autohealing check on the kubelet |
| allow-k3s-internal | node SA -> node SA | tcp 6443, 10250, 30080; udp 8472 | API server, kubelet, NodePort between nodes, flannel VXLAN |
| allow-app-to-db | node SA -> db SA | tcp 3306, 8123 | app to MySQL and ClickHouse, matched by service account |
| allow-db-replication | db SA -> db SA | tcp 3306 | replica pulls binlogs from the primary |
| allow-iap-ssh | 35.235.240.0/20 | tcp 22 | SSH only through Identity-Aware Proxy |
| deny-all-ingress | 0.0.0.0/0 | all, priority 65000, logged | explicit default deny |

No rule allows inbound traffic from 0.0.0.0/0. Users only reach the ALB on 80 and 443.

### Second layer

The global network firewall policy `ci-daulet-tokhtarov-8413-db-guard` is checked before the VPC rules (`network_firewall_policy_enforcement_order = BEFORE_CLASSIC_FIREWALL`). For the db subnet it passes app subnet -> 3306/8123, db subnet -> 3306 and IAP -> 22 on to the VPC rules (`goto_next`) and denies and logs the rest. A packet to the database has to pass both the policy and a VPC rule, so one wrong VPC rule does not open it. This plays the role of a NACL on the DB subnets.

### Evidence

evidence/db-isolation-*.log from `scripts/test-db-isolation.sh`: from the internet the DB is unreachable, from a temporary VM in the public subnet it is blocked, from the k3s server it is open. Screenshot 9.

## 4. Compute, Linux and the Kubernetes cluster

### Templates and startup scripts

| Role | Terraform resource | Startup script |
|---|---|---|
| k3s server | `google_compute_instance.server` | `infra/templates/k3s-server.sh.tftpl` |
| k3s agent | `google_compute_instance_template.agent` + regional MIG | `infra/templates/k3s-agent.sh.tftpl` |
| MySQL primary / replica | `google_compute_instance.mysql["primary"/"replica"]` | `infra/templates/mysql.sh.tftpl` |
| ClickHouse | `google_compute_instance.clickhouse` | `infra/templates/clickhouse.sh.tftpl` |

The scripts are idempotent and run on every boot, so a new VM comes up configured with no manual steps. They hold no passwords or tokens. They call `gcloud secrets versions access` as the VM's service account.

### Hardening

- MySQL runs as `mysql`, ClickHouse as `clickhouse`, the app container as UID 10001 with a read-only root filesystem and all capabilities dropped. k3s and the backup timers run as root, since they manage the node and read the MySQL data directory.
- `unattended-upgrades` is on for every VM. Images are Ubuntu 24.04 LTS with Shielded VM (secure boot, vTPM, integrity monitoring).
- Open ports are listed in evidence/server-systemctl.txt and evidence/db-systemctl.txt (`ss -tulpn`). The MySQL X protocol is off (`mysqlx = OFF`).
- No VM has an external IP. SSH goes through IAP with OS Login (`enable-oslogin=TRUE`, project SSH keys blocked).

### Cluster

One k3s server (e2-small, zone b, tainted `CriticalAddonsOnly`) and a regional MIG of Spot n1-standard-1 agents in zones b and c, min 2, max 3. Each agent reads the join token from Secret Manager at boot and gets its `topology.kubernetes.io/zone` label from the metadata server.

Evidence: evidence/k8s-nodes.txt, screenshot 2.

### Workload

- Deployment `recipe-book`: 2 replicas, requests 100m CPU / 160Mi, limits 500m / 384Mi, liveness `/healthz`, readiness `/readyz`, `runAsNonRoot`, UID 10001, `readOnlyRootFilesystem`, seccomp RuntimeDefault. The namespace enforces the `restricted` Pod Security Standard.
- Zone spread: `topologySpreadConstraints` on `topology.kubernetes.io/zone`, `maxSkew: 1`, `DoNotSchedule`, `nodeTaintsPolicy: Honor`, plus a soft spread by hostname.
- Service `recipe-book` (ClusterIP :80) -> Ingress (Traefik) -> Traefik NodePort 30080 -> global ALB.
- ConfigMap `recipe-book-config`: APP_NAME, DB_URL with a `${DB_PASSWORD}` placeholder and host `mysql.db.internal`, STORAGE_BACKEND=gcs, BUCKET, password policy values.
- Secret: `deploy/deploy.sh` runs on the k3s server, reads `mysql-app-rw`, `app-secret-key` and `clickhouse-app` from Secret Manager into a tmpfs directory, builds `recipe-book-secrets` with `kubectl create secret --dry-run | kubectl apply`, then deletes the files. Pods mount it read-only (mode 0440, group 10001) and read it through `DB_PASSWORD_FILE`, `SECRET_KEY_FILE`, `CLICKHOUSE_URL_FILE`. A hash of the values is a pod annotation, so a password change restarts the pods.

Evidence: evidence/k8s-pods.txt, evidence/k8s-all.txt.

### HPA

`autoscaling/v2`, CPU `averageUtilization: 60`, min 2, max 8. Scale-up has no stabilization window and can double the pods every 15 s. Scale-down waits 180 s and then removes one pod per minute.

Evidence: evidence/k8s-hpa.txt.

### Rolling update and rollback

`maxUnavailable: 0`, `maxSurge: 1`, `minReadySeconds: 5`, and a 10 s `preStop` sleep so Traefik stops routing to a pod before it exits. A CI deploy (ReplicaSet `7cdc64ddcd`) rolled out at 21:42 to 21:43 UTC while `scripts/probe.sh` was running for the zone drill: 0 failed requests out of 704 (evidence/probe-20261210-214254.log).

Rollback: the `rollback` workflow runs `kubectl rollout undo`. The deploy job also runs `rollout undo` itself if the new pods never get ready. Screenshot 26: run 48663359762 finished in 57 s and took the deployment from revision 9 back to the template of revision 8, which then shows up as revision 10 in evidence/k8s-rollout.txt.

### Node/zone failure drill

Done inside the zone drill (section 13). Both zone b agent VMs were drained and deleted at 21:42:43 UTC. The evicted pods were running on the zone c agent about 25 s after the drain. The MIG started two new VMs right away and they were running at 21:45:02. The probe showed 0 failed requests out of 704.

## 5. Load balancing and auto scaling

### LB listeners, health checks and backends

- Forwarding rules: 443 (HTTPS proxy, SSL policy MODERN, TLS 1.2+) and 80 (redirect to HTTPS) on one global IP.
- Backend service `ci-daulet-tokhtarov-8413-app`: EXTERNAL_MANAGED, named port `http:30080`, backend is the regional MIG in both zones, balancing mode UTILIZATION 0.8, request logging 100 %.
- Health check: HTTP `/readyz` on 30080 every 5 s. It goes through Traefik to a pod, so a node counts as healthy only if the app on it can reach MySQL and the bucket.

Evidence: evidence/lb-health.txt.

### Scaling policies

| Level | Policy | Why it fits spiky traffic |
|---|---|---|
| Pods | HPA, 60 % CPU, min 2, max 8, fast up, slow down | spikes are short; a new pod starts in about 10 s, and keeping pods for 3 minutes covers a second spike |
| Nodes | MIG autoscaler, 60 % CPU target, min 2, max 3, cooldown 120 s, scale-in at most 1 VM per 10 min | adds a node when pods fill the agents; the scale-in limit keeps nodes between spikes |

### Load test

k6, `loadtest/spike.js`: 1 min at 5 VUs, up to 120 VUs in 30 s, hold 4 min, back to 5, wait 3 min, second spike to 150 VUs. Mix: 60 % list recipes, 20 % create recipe, 20 % password check.

Results (12 min 30 s, evidence/loadtest-k6.txt):

- 102 180 requests, 136 req/s on average, about 250 req/s at the peaks on the LB chart.
- p95 687 ms, p90 513 ms. 6 responses with status 500 or above (0.006 %). Both k6 thresholds passed (p95 < 1000 ms, failures < 1 %).
- Pods went from 2 to 8 in about 25 s after the first spike (21:28:54 to 21:29:19 UTC, CPU at 200 % of the target, evidence/loadtest-hpa.txt).
- The MIG added a third agent, `agent-d1h3`, at about 21:31:30, roughly 2.5 min after the spike.
- Pods were back at 2 by 21:43. The MIG removed the third VM at 21:56, in line with the 1 VM per 10 min limit.

Evidence: screenshots 10 to 13.

### Self-healing

- Pod kill (`scripts/drill-pod-kill.sh`): `recipe-book-7cdc64ddcd-6gjdg` deleted at 22:03:51 UTC. The ReplicaSet created a new pod within a second, and the deployment was 2/2 ready at the next check at 22:04:37. Each check takes a few seconds of IAP SSH, so the real time is shorter. Probe: 0 failed out of 117. Evidence: evidence/drill-pod-kill-20261210-220311.log, screenshot 18.
- Node termination: two agent VMs deleted in the zone drill, recreated in about 2.5 min, the LB kept serving (0 failed out of 704).

### HTTPS

Google-managed certificate for `<ip-with-dashes>.nip.io` and a self-signed one for the bare IP (ADR-004). HTTP redirects to HTTPS. Evidence: evidence/certs.txt, screenshot 5.

## 6. Storage

### Bucket settings

Bucket `ci-daulet-tokhtarov-8413-files` in europe-west1: uniform bucket-level access, public access prevention `enforced`, versioning on, Google-managed encryption keys. Lifecycle from `infra/modules/storage/main.tf`:

```json
{"rule": [
  {"action": {"type": "Delete"}, "condition": {"daysSinceNoncurrentTime": 7, "isLive": false}},
  {"action": {"type": "SetStorageClass", "storageClass": "NEARLINE"}, "condition": {"age": 30, "matchesPrefix": ["items/"], "matchesStorageClass": ["STANDARD"]}},
  {"action": {"type": "Delete"}, "condition": {"age": 30, "matchesPrefix": ["backups/"]}}
]}
```

Evidence: evidence/bucket.txt.

### Signed URLs

`GET /api/items/{id}/attachment/url` returns a V4 signed URL valid for 300 s. The VM has no private key, so the app signs through the IAM signBlob API as the node service account, which has `iam.serviceAccountTokenCreator` on itself only.

Evidence: evidence/signed-url.txt: HTTP 200 right away, HTTP 400 (ExpiredToken) after 310 s.

### DB data disk

MySQL and ClickHouse data are on separate pd-balanced disks (`device_name = data`) mounted at `/var/lib/mysql` and `/var/lib/clickhouse`. The OS is on the boot disk. Snapshot policy `ci-daulet-tokhtarov-8413-db-snapshots`: hourly, kept 30 days, kept after the disk is deleted.

Evidence: evidence/disks.txt, evidence/snapshots.txt.

## 7. Self-hosted database

### Engine, versions, placement

MySQL 8.0 from the Ubuntu 24.04 package (`8.0.46-0ubuntu0.24.04.6`). Primary `ci-daulet-tokhtarov-8413-mysql-primary` in europe-west1-b, replica `...-mysql-replica` in europe-west1-c, both e2-small with a 20 GB data disk.

### Replication

GTID auto-position, ROW binlogs, `sync_binlog=1`, replica in `super_read_only`. The replica connects as `repl`, which is allowed only from the db subnet.

Evidence: evidence/db-replication.txt (`SHOW REPLICA STATUS`: both threads Yes, Seconds_Behind_Source 0, Auto_Position 1), screenshot 3.

### ClickHouse

On every create, update, delete and attach the app writes a row to `recipes.events` (ts, action, item_id, owner) through `CLICKHOUSE_URL`. User `analytics` sees only database `recipes` and only from 10.0.0.0/8. The `default` user works only from localhost. Example query:

```sql
SELECT toStartOfHour(ts) AS hour, action, count() FROM recipes.events GROUP BY hour, action ORDER BY hour;
```

Evidence: evidence/clickhouse.txt.

### Roles

| Role | Host | Grants | Denied action shown |
|---|---|---|---|
| admin | localhost | ALL on `recipes.*` WITH GRANT OPTION; schema owner, never used by the app | (full rights on its schema) |
| app_rw | 10.158.16.0/255.255.240.0 (app subnet) | SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX on `recipes.*` | `DROP TABLE recipes.items` -> ERROR 1142 |
| app_ro | app subnet | SELECT on `recipes.*` | `INSERT INTO recipes.items ...` -> ERROR 1142 |
| repl | db subnet | REPLICATION SLAVE | `SELECT * FROM recipes.items` -> ERROR 1142 |
| monitor | localhost | PROCESS, REPLICATION CLIENT, SELECT | used by the Ops Agent only |

`app_rw` has CREATE, ALTER and INDEX because the template app creates its table at startup. If migrations ran as `admin`, these could go.

The users exist only for the app subnet, so `scripts/test-db-roles.sh` runs the mysql client as a short-lived pod in k3s (evidence/db-roles.txt, evidence/db-denied.txt, screenshot 15):

```
as app_rw: DROP TABLE recipes.items
ERROR 1142 (42000) at line 1: DROP command denied to user 'app_rw'@'10.158.16.8' for table 'items'
as app_ro: INSERT INTO recipes.items(title) VALUES ('x')
ERROR 1142 (42000) at line 1: INSERT command denied to user 'app_ro'@'10.158.16.8' for table 'items'
```

Both users can still run `SELECT COUNT(*) FROM recipes.items` (20 593 rows at that moment).

### Password policy

`component_validate_password`: length 14, policy MEDIUM, mixed case 1, number 1, special characters 0 (the variant does not require a symbol), saved with `SET PERSIST`.

Evidence: evidence/db-weak-password.txt (`CREATE USER ... IDENTIFIED BY 'recipes2026'` -> ERROR 1819), evidence/password-api.txt (`/api/admin/check-password` returns `ok: false` for the same password). `tests/test_policy.py` in CI checks that the generator settings in `infra/modules/secrets/main.tf` always give passwords that pass the policy.

### Backups and RPO

| Layer | Schedule | Where | Kept |
|---|---|---|---|
| Disk snapshots | hourly | snapshots in europe-west1 | 30 days |
| mysqldump of `recipes` | every 6 h (systemd timer) | `gs://...-files/backups/mysql/full/` | 30 days (lifecycle) |
| Binlogs | every 5 min (systemd timer, FLUSH + upload) | `gs://...-files/backups/mysql/binlog/<host>/` | 30 days |
| Replica | continuous | zone c | live |

While the replica is alive, the loss window is the replication lag, a few seconds. If both nodes are lost, I restore the last dump plus binlogs and lose at most about 10 minutes (the 5 minute timer plus the open binlog). Both are under the 15 min RPO, apart from the failover gap described below.

Evidence: evidence/bucket-backups.txt, `systemctl list-timers` in evidence/db-systemctl.txt.

### Restore test

`scripts/drill-restore.sh` takes the newest dump from the bucket, loads it into a new database `recipes_restore` on the replica VM with binlog off, compares row counts with the live database and drops it.

Result: 14 s for 20 593 rows, the same count as the live table. RTO target is 1800 s. The dump `20261210T215438Z.sql.gz` (141 KiB) was made with `systemctl start mysql-backup-full` 40 s before the test, right after the load test. Evidence: evidence/drill-restore-20261210-215514.log, screenshot 16.

### Failover drill

`scripts/drill-db-failover.sh`, with a writer creating one recipe per second through the LB:

1. Stop the primary VM (simulated host or zone failure).
2. On the replica: `STOP REPLICA; RESET REPLICA ALL; SET PERSIST super_read_only=OFF, read_only=OFF`.
3. Point `mysql.db.internal` to the replica IP (Cloud DNS, TTL 30 s).
4. `kubectl rollout restart deployment/recipe-book` so the pools reconnect.
5. Wait for the first successful write through the LB.

Result at 22:15 UTC (evidence/drill-db-failover-*.log, screenshots 20 to 22):

- 66 s from stopping the primary to the first successful write. RTO target is 1800 s.
- The writer made 51 attempts and 1 timed out.
- 13 acknowledged writes were lost. Writes 23 to 36 are missing on the new primary, and 23 to 35 exist only on the old one. GTID sets after the drill: old primary `...2004:1-20641`, new primary `...2004:1-20628`. That is about 14 s of writes, under the 15 min RPO, but it is still data loss.

Cause: `gcloud compute instances stop --async` only asks the VM to shut down. MySQL on the old primary kept running for several seconds. The script promoted the replica 6 s after T0, but the app pods still had connections to the old primary and kept writing there until it stopped. Rows `drill recipe 23` to `35` were written from 22:15:42 to 22:16:02, up to 36 s after T0. Their ids 20616 to 20628 were later given to other rows on the new primary, so putting them back by hand would mean renumbering. It is a small split brain.

The drill script had a bug too: `comm` got numerically sorted input, so it never printed the lost count. I counted with the GTID sets and the rows on the new primary, then fixed the sort in the script.

Fix for next time: fence first, promote second. The script should wait until the old VM is `TERMINATED`, or block 3306 on it with a firewall rule, before `STOP REPLICA` on the replica. Semi-synchronous replication would also keep acknowledged writes on the replica.

After the drill, `scripts/db-switchback.sh` started the old primary, found its extra transactions with `GTID_SUBTRACT`, reseeded it from the new primary (`mysqldump --set-gtid-purged=ON`) and made it a replica. Then it did a planned switchover back so the roles match Terraform again. Writes were frozen for 80 s and nothing was lost, because the script waits until the primary VM has every GTID of the replica VM before promoting it (screenshot 25).

### Self-hosted vs managed

| Aspect | Self-hosted (this project) | Managed (Cloud SQL) |
|---|---|---|
| Backups | my own timers for dumps and binlogs plus a snapshot policy; I have to check they run | daily backups and PITR from binlogs, one setting |
| Patching | unattended-upgrades for the OS; MySQL minor versions come with apt; major upgrades are on me | Google patches in a maintenance window I pick |
| Failover | async replica, scripted manual failover, 66 s in the drill, 13 acknowledged writes lost without fencing, a second script to rebuild the old primary | HA standby in another zone, automatic failover in about a minute |
| Monitoring | Ops Agent MySQL receiver, my own replica lag alert | built-in metrics and Query Insights |
| Cost | 2 x e2-small + 2 x 20 GB disks, about 30 USD a month | db-custom-1-3840 with HA and 20 GB SSD is about 105 USD a month at the us-central1 list price (HA vCPU 0.0826 USD/h, HA memory 0.014 USD/GiB-h, HA SSD about 0.34 USD/GB-month); europe-west1 costs a bit more |
| Effort | about 15 hours to build, debug and test, one hour of it on the bind-address bug | minutes to create |

For a team without a DBA I would pick Cloud SQL. HA failover and PITR are hard to get right, and when they break nobody notices until the restore. Self-hosting makes sense when the engine or config is not offered as a service (ClickHouse here), when the budget is very tight at small sizes, or when the team already runs databases on VMs.

## 8. Identity and secrets

### Service accounts

| Account | Can do | Cannot do |
|---|---|---|
| `...-node` (k3s server and agents) | read 4 secrets: k3s-token, mysql-app-rw, clickhouse-app, app-secret-key; pull from the project's Artifact Registry repo; read and write objects under `items/` only (IAM condition); read bucket metadata; sign blobs as itself (signed URLs); write logs and metrics | read DB admin or replication passwords; touch `backups/`; push images; any compute or IAM admin action |
| `...-db` (MySQL, ClickHouse) | read the 7 DB secrets; read and write `backups/` only; write logs and metrics | anything under `items/`; read the app secret key or the k3s token; pull images |
| `...-ci` (GitHub Actions via WIF) | push to the Artifact Registry repo; IAP tunnel; OS Admin Login; compute viewer; act as the node account (needed for OS Login on those VMs) | read any secret; change infrastructure; be used from another repository (WIF condition `assertion.repository == "<owner>/<repo>"`) |

There are no service account keys. Evidence: evidence/iam-sa.txt, evidence/iam-policy.txt.

### Secrets

Secret Manager holds `mysql-admin`, `mysql-app-rw`, `mysql-app-ro`, `mysql-repl`, `mysql-monitor`, `clickhouse-app`, `clickhouse-admin`, `app-secret-key` (48 chars) and `k3s-token`. Values come from Terraform `random_password`.

- VMs read them at boot and write them to `/etc/mysql/platform-secrets/*` (dir 0700, files 0400, root) or `/etc/rancher/k3s/cluster-token` (0400). ClickHouse stores only SHA-256 hashes.
- Pods get them from the Kubernetes Secret built at deploy time (section 4), mounted read-only, mode 0440, group 10001.

Evidence: evidence/secrets.txt, `ls -l` of the secret directories.

### No secrets in git, images, user data or outputs

- gitleaks scans the full history on every push (screenshot 4).
- Startup scripts contain only secret names. `terraform state show` of an instance shows no passwords in metadata.
- The Trivy image scan includes secret scanning, and the Dockerfile copies only `app/`.
- `infra/outputs.tf` has secret names only. Terraform state does hold the generated values and the self-signed TLS key, so the state bucket `gs://ci-daulet-tokhtarov-8413-tfstate` is private, uniform access, public access prevention, versioned, and only I can read it.

### Rotation plan for app_rw

1. Add a secret version: `gcloud secrets versions add ...-mysql-app-rw --data-file=-`.
2. On the primary as admin: `ALTER USER 'app_rw'@'10.158.16.0/255.255.240.0' IDENTIFIED BY '<new>' RETAIN CURRENT PASSWORD;` Both passwords now work (MySQL 8 dual password).
3. Re-run the deploy workflow. `deploy.sh` rebuilds the Kubernetes Secret, the hash annotation changes and pods roll one by one with the new password.
4. `ALTER USER 'app_rw'@'...' DISCARD OLD PASSWORD;`
5. Disable the old secret version.

Rotation performed: no. Thanks to dual passwords it can be done during the defense without downtime.

## 9. Containers and CI/CD

### Image

Multi-stage Dockerfile from the template. Dependencies go into a venv in the build stage, the runtime is `python:3.12-slim` with `apt-get upgrade`, non-root user 10001, HEALTHCHECK. Registry: Artifact Registry `europe-west1-docker.pkg.dev/<project>/ci-daulet-tokhtarov-8413/recipe-book`, `immutable_tags = true`, tag is the full git SHA, cleanup keeps the last 15. Trivy fails the build on fixable CRITICAL CVEs.

Evidence: evidence/registry.txt, evidence/ci/trivy-image.txt.

### Pipeline stages

`.github/workflows/ci.yml`: test (ruff, pytest), secrets-scan (gitleaks) and iac (terraform fmt, validate, shellcheck, Trivy config) run in parallel, then image (build, Trivy, push on main), then deploy (main only).

Screenshot 4 is green run 7 (all five jobs, 3 min 38 s). Two runs on main were blocked by checks before anything was deployed:

- Run 4: Trivy config failed on KSV-0041 (CRITICAL), the kube-state-metrics ClusterRole could read Secrets. I removed `secrets` from the role and passed an explicit `--resources` list.
- Run 48658965887: shellcheck failed on a new drill script (SC1083, an unquoted `{...}` in a jsonpath argument), and `image` and `deploy` were skipped (screenshot 19). Fixed by quoting the argument.

### Deploy and rollback

The deploy job copies `deploy/` and `k8s/` to the k3s server over IAP and runs `deploy.sh deploy <image> <sha> <prefix> <bucket>`, which applies the manifests and runs `kubectl rollout status --timeout=300s`. If the pods never get ready, it runs `rollout undo` and the job fails. A smoke test then checks that `/info` on the LB returns the new SHA.

Rollback evidence: screenshot 26 and evidence/k8s-rollout.txt.

### CI cloud authentication

GitHub OIDC token -> Workload Identity Federation provider (only my repository is allowed) -> short-lived token for `...-ci`. GitHub stores nothing long-lived, the repository Variables hold only names and IDs. A leaked JSON key works from anywhere until someone deletes it, while a WIF token lasts an hour and works only for this repository.

## 10. Security checks: findings table

| Check | Tool | Finding | Severity | Status (fixed / accepted + why) |
|---|---|---|---|---|
| Secret scan | gitleaks (full history, CI) | no leaks (evidence/ci/gitleaks.sarif has an empty results list) | n/a | passing |
| Image scan | Trivy image (CI) | Debian 13.8 base: 170 OS package CVEs (0 critical, 47 high, 55 medium, 68 low); Python packages: 12 (10 medium, 2 low). evidence/ci/trivy-image.txt | up to HIGH | accepted: the gate fails only on fixable CRITICAL and there are none; the HIGH ones have no fixed Debian package yet, `apt-get upgrade` in the Dockerfile picks fixes up on the next build |
| IaC scan | Trivy config (CI) | KSV-0041: kube-state-metrics could read Secrets (run 4) | CRITICAL | fixed: role without `secrets` |
| IaC scan | Trivy config (CI) | GCP-0029 / GCP-0076: subnets without VPC flow logs | LOW / MEDIUM | accepted: flow logs are billed per GB; firewall and db-guard deny rules are logged instead |
| IaC scan | Trivy config (CI) | KSV-0109, KSV-01010: ConfigMap keys look like secrets (`PASSWORD_MIN_LENGTH`, `SIGNED_URL_TTL`) | HIGH / MEDIUM | accepted: false positive, these are policy numbers; real secrets are in a Secret |
| IaC scan | Trivy config (CI) | KSV-0013: image without a tag in the manifest | MEDIUM | accepted: `deploy.sh` sets the image to the full git SHA at deploy time |
| IaC scan | Trivy config (CI) | 32 findings on the monitoring stack (Grafana, Prometheus, kube-state-metrics): no `allowPrivilegeEscalation: false`, no `drop: ALL`, writable root FS, no CPU limit | up to HIGH | accepted for now: internal tools, not exposed to the LB; next step is the same securityContext as the app |
| IaC scan | Trivy config | GCP-0033, GCP-0034, GCP-0066: disks and bucket without a customer-managed key | LOW | accepted: Google-managed AES-256 keys; CMEK adds KMS cost and key management |
| Password policy | MySQL validate_password, app checker, `tests/test_policy.py` | weak password rejected by the DB and the API; generator always meets the policy | n/a | passing |
| Network review | manual | no inbound 0.0.0.0/0 except LB 80/443; DB only from the app SA; second layer on the db subnet | n/a | ok |
| Storage review | manual | public access prevention enforced, uniform access, versioning, encryption at rest | n/a | ok |
| IAM review | manual | no SA keys; secrets per SA; bucket access by prefix; CI cannot read secrets | n/a | ok; `iam.serviceAccountUser` for CI on the node SA is wider than I want, but OS Login needs it |
| TLS | manual + SSL Labs (nip.io name) | TLS 1.2+, MODERN profile, HTTP redirects | n/a | ok; self-signed for the bare IP accepted (ADR-004) |

## 11. Infrastructure as Code

### Module structure

```
infra/
  versions.tf  variables.tf  main.tf  outputs.tf  terraform.tfvars
  modules/ network  iam  secrets  storage  database  cluster  lb  monitoring
  templates/ k3s-server.sh.tftpl  k3s-agent.sh.tftpl  mysql.sh.tftpl  clickhouse.sh.tftpl
```

State is in the GCS backend `gs://ci-daulet-tokhtarov-8413-tfstate/platform`, created by `scripts/bootstrap.sh`. GCS locks the state during apply. The bucket is private and versioned, so a broken state can be rolled back to an older generation. Variant values are in `infra/terraform.tfvars`, with no secrets.

### fmt and validate in CI

Job `iac` runs `terraform fmt -check -recursive` and `terraform init -backend=false && terraform validate`. Screenshots 4 and 19 show it green and blocked.

### Reproducibility

The first `terraform apply` into the empty project created everything in one run. After the bind-address fix I rebuilt the MySQL VMs and their data disks with `terraform apply -replace`, and they came up configured with no manual steps (replication Yes/Yes, lag 0). A CI deploy takes 3 to 3.5 min from push to smoke test. `terraform destroy` will be timed at teardown after grading.

## 12. Monitoring and logging

### Dashboards

- Cloud Monitoring dashboard `ci-daulet-tokhtarov-8413 platform` (Terraform): LB requests by class, 5xx per minute, p95 latency, VM CPU and memory, MIG size, MySQL replica lag, MySQL threads, disk usage.
- Grafana `recipe-book (k3s)` (`k8s/monitoring/recipe-book-dashboard.json`): requests per route, p95 latency, 5xx rate, item count, DB up, HPA replicas, pod restarts, pod CPU vs request, ready pods per zone.

Screenshots 7 and 13 show the Cloud Monitoring dashboard. Grafana has no public endpoint. I open it with `kubectl -n monitoring port-forward svc/grafana 3000` through the k3s server.

### Alerts

| Alert | Threshold | Source |
|---|---|---|
| VM CPU | > 80 % for 2 min | compute.googleapis.com/instance/cpu/utilization |
| LB 5xx | > 10 per minute for 1 min | loadbalancing.googleapis.com/https/request_count, class 500 |
| p95 latency | > 1000 ms for 5 min | loadbalancing.googleapis.com/https/total_latencies |
| Site unreachable | uptime check on /healthz fails for 2 min | uptime check through the LB |
| MySQL replica lag | > 60 s for 2 min | Ops Agent mysql.replica.time_behind_source (PromQL) |
| Disk usage | > 80 % for 5 min | agent.googleapis.com/disk/percent_used |

All of them send email. These fired and resolved during the project (UTC, the console shows UTC+5), screenshot 14:

- VM CPU > 80 % during the load test: k3s server 21:31:04 to 21:31:35 and 21:42:43 to 21:45:01, ClickHouse 21:36:39 to 21:39:37, MySQL primary 21:38:02 to 21:39:08.
- LB 5xx > 10/min: 20:45:35 to 20:46:29 and 21:02:35 to 21:04:30, while MySQL listened only on 127.0.0.1 (see section 14).
- Site unreachable: 20:18:56 to 21:08:50, from the first deploy until the MySQL fix.

The disk alert also fired at 20:23 to 20:27 on the snap `/dev/loop*` devices, which are always 100 % full. The filter now skips them, but those early incidents stay open until they close on their own.

### Centralized logs

The Ops Agent on every node ships `/var/log/pods/*/*/*.log`, strips the CRI prefix and parses the JSON. The DB VMs ship the MySQL error and slow logs. The LB logs every request with a trace id, and the app uses the same id (`X-Cloud-Trace-Context`) as `request_id`.

Saved query in Logs Explorer. Step 1, find the LB entry:

```
resource.type="http_load_balancer"
httpRequest.requestUrl:"/api/items"
```

Step 2, copy the id from the `trace` field (`projects/<p>/traces/<ID>`) and find the app line:

```
jsonPayload.request_id="<ID>"
```

Screenshot 24 shows the same lookup with `gcloud logging read`: the LB entry has trace `14dac1973a90c33915d5be397c93e5bf`, and the app line for `GET /api/items` has the same `request_id`.

## 13. High availability, Well-Architected and cost

### Zone-failure drill results

`scripts/drill-zone.sh europe-west1-b` ran at 21:41 UTC, right after the load test. Zone b had two agents (`lr1n` and the scaled-out `d1h3`) and 8 app pods were running.

- 21:41:42: cordon and drain of both zone b agents. By 21:42:43 every app pod was running on `agent-nbjt` in zone c.
- 21:42:43: both VMs deleted from the MIG. The MIG started two new VMs at once, running at 21:45:02.
- At the same time a CI deploy rolled the app to a new ReplicaSet, so the drill also covered a rolling update on one remaining node.
- `scripts/probe.sh` hit `/readyz` through the LB from 21:42:55 for 16 minutes: 704 requests, 0 failed, longest outage 0 s (screenshot 17).

Both new VMs landed in zone b, because zone c still had `nbjt` and the MIG keeps zones even. The autoscaler removed one at 21:56. The probe started 12 s after the drain ended, so the drain itself is covered only by the CI smoke test and the uptime check, which did not fire. Evidence: evidence/drill-zone-20261210-214110.log, evidence/probe-20261210-214254.log.

The k3s server and the MySQL primary are in zone b too. A real loss of zone b would also need the DB failover from section 7, and the control plane would be down until the server VM is back (ADR-003).

### Well-Architected review

I used the Google Cloud Architecture Framework, grouped by the six AWS Well-Architected pillars from the course.

- Operational excellence: Terraform plus idempotent startup scripts; deploys through CI with a readiness gate and automatic rollback; drills are scripts that write logs to `evidence/`.
- Security: no public IPs, SSH only through IAP, firewall by service account plus a deny-by-default policy on the db subnet, one service account per role with prefix-scoped bucket access, Secret Manager, WIF instead of keys, gitleaks and Trivy in CI, restricted Pod Security.
- Reliability: agents and MySQL in two zones, HPA min 2 with zone spread, MIG autohealing, LB health check on `/readyz`, a replica and three backup layers, restore and failover tested. Weak spots: one k3s server and manual DB failover.
- Performance efficiency: pods scale in seconds and nodes in minutes; analytics writes go to ClickHouse, not MySQL; attachments download straight from GCS with signed URLs.
- Cost optimization: Spot agents, one NAT, small machine types, lifecycle rules for old files and backups, a 40 USD budget alert with credits excluded.
- Sustainability: europe-west1 has a high share of carbon-free energy, agents scale in when idle, and the platform is deleted after grading.

### Cost

List prices, 24/7 for a month, europe-west1, rounded:

| Item | Qty | Approx. USD/month |
|---|---|---|
| e2-small (k3s server, MySQL x2, ClickHouse) | 4 | ~54 |
| n1-standard-1 Spot agents | 2 (up to 3) | ~16 |
| pd-balanced boot 6 x 20 GB + data 50 GB | 170 GB | ~19 |
| Global LB forwarding rules | 2 | ~18 |
| Cloud NAT (per VM-hour) + data | 6 VMs | ~6 |
| Snapshots, Secret Manager, DNS, Artifact Registry, logs | | ~4 |
| Total | | ~117 |

Running 24/7 would cost about 3 times the 40 USD cap. The platform runs only while I build, test and demo, and the trial credits cover it. The budget `ci-daulet-tokhtarov-8413 monthly cap` is 40 USD with alerts at 50 %, 90 %, 100 % and forecast 100 % (screenshot 23). The final spend is in Billing > Reports.

Done:

1. k3s agents on Spot VMs, about 70 % cheaper than on-demand.
2. One regional Cloud NAT instead of one per zone (ADR-001).
3. Bucket lifecycle (Nearline after 30 days, old versions deleted after 7 days, backups after 30) and Artifact Registry cleanup.
4. e2-small machines and 20 GB disks.

Next, to fit 24/7 under 40 USD: stop the DB tier and set the MIG to 0 outside working hours with a scheduled job, or move ClickHouse onto the replica VM, and use e2-micro for the k3s server.

### Teardown proof

After grading: `terraform -chdir=infra destroy`, then `gcloud storage rm -r gs://ci-daulet-tokhtarov-8413-tfstate`, then screenshots of Compute Engine, VPC networks and Cloud Storage with nothing left under the prefix.

## 14. Reflection

### Hardest problem

After the first deploy the site was down from 20:18 to 21:08 UTC and the LB returned 5xx. The pods could not connect to MySQL. It took about an hour to find out why: MySQL was listening only on 127.0.0.1, for two reasons at once. A `umask 077` in my startup script made my own config file unreadable for mysqld, so it was skipped. And Ubuntu's `mysqld.cnf`, which is read after mine, set `bind-address = 127.0.0.1` again. I fixed both in `infra/templates/mysql.sh.tftpl` and rebuilt the DB VMs with `terraform apply -replace`.

### What I would do differently or next

- Three k3s servers with embedded etcd, once the quota allows it.
- Automatic MySQL failover (orchestrator or MySQL Router) with fencing, instead of the script.
- Point-in-time restore from the uploaded binlogs as part of the restore drill.
- A real domain in Cloud DNS instead of nip.io.
- Migrations as `admin`, then remove CREATE and ALTER from `app_rw`.

### Sources and tools used

- Course template repository weeebdev-edu/css4005-final-project, the assignment, rubric and report template.
- Google Cloud docs: Cloud NAT, network firewall policies, regional MIGs and autoscaler, external Application LB, managed certificates, Workload Identity Federation, Ops Agent MySQL integration, snapshot schedules, Cloud SQL pricing.
- k3s docs (install, config file, Traefik HelmChartConfig), Kubernetes docs (HPA v2, topology spread constraints).
- MySQL 8.0 reference manual: GTID replication, validate_password, dual passwords.
- ClickHouse docs: Debian install, users.xml.
- k6 docs.

## Appendix: screenshots

Terminal screenshots show UTC. The Cloud console shows UTC+5.

| # | What it shows | Section |
|---|---|---|
| 1 | `terraform output`: LB IP, nip.io URL, bucket, DB host names, secret names | 11 |
| 2 | k3s nodes with their zone label | 4 |
| 3 | `SHOW REPLICA STATUS` on the replica: IO and SQL threads Yes, lag 0 | 7 |
| 4 | Green CI run 7: test, secrets-scan, iac, image, deploy | 9 |
| 5, 6 | The app through the LB and `/readyz` with db and storage checks | 5 |
| 7 | Cloud Monitoring dashboard before the load test | 12 |
| 8 | Alert policies | 12 |
| 9 | `scripts/test-db-isolation.sh`: internet and public tier blocked, app tier open | 3 |
| 10, 11 | HPA 2 to 8 pods, MIG adds a third agent | 5 |
| 12, 13 | k6 summary and the dashboard during the load test | 5 |
| 14 | Alerts that fired and resolved | 12 |
| 15 | `app_rw` DROP and `app_ro` INSERT denied with ERROR 1142 | 7 |
| 16 | Restore drill: 20 593 rows in 14 s | 7 |
| 17 | Probe during the zone drill: 704 requests, 0 failed | 13 |
| 18 | Pod kill with the probe running | 5 |
| 19 | CI run blocked by shellcheck, image and deploy skipped | 9 |
| 20, 21, 22 | DB failover: 66 s downtime, the gap in the writer's rows, the 13 extra GTIDs and rows on the old primary | 7 |
| 23 | Budget of 40 USD with alerts at 50, 90 and 100 % | 1, 13 |
| 24 | LB log trace id and the app log line with the same `request_id` | 12 |
| 25 | `scripts/db-switchback.sh`: old primary back as a replica, planned switchover in 80 s, replication Yes/Yes | 7 |
| 26 | The `rollback` workflow and `kubectl rollout history` | 4, 9 |

![1](docs/screenshots/01-terraform-outputs.png)
![2](docs/screenshots/02-k3s-nodes-two-zones.png)
![3](docs/screenshots/03-mysql-replication.png)
![4](docs/screenshots/04-ci-green.png)
![5](docs/screenshots/05-app-home.png)
![6](docs/screenshots/06-app-readyz.png)
![7](docs/screenshots/07-dashboard-before-load.png)
![8](docs/screenshots/08-alert-policies.png)
![9](docs/screenshots/09-db-isolation.png)
![10](docs/screenshots/10-hpa-scale-out.png)
![11](docs/screenshots/11-mig-third-node.png)
![12](docs/screenshots/12-k6-summary.png)
![13](docs/screenshots/13-dashboard-load-test.png)
![14](docs/screenshots/14-alerts-fired-resolved.png)
![15](docs/screenshots/15-db-roles-denied.png)
![16](docs/screenshots/16-restore-drill.png)
![17](docs/screenshots/17-probe-zone-drill.png)
![18](docs/screenshots/18-pod-kill.png)
![19](docs/screenshots/19-ci-blocked-shellcheck.png)
![20](docs/screenshots/20-db-failover.png)
![21](docs/screenshots/21-failover-gap.png)
![22](docs/screenshots/22-errant-gtids.png)
![23](docs/screenshots/23-budget.png)
![24](docs/screenshots/24-log-correlation.png)
![25](docs/screenshots/25-db-switchback.png)
![26](docs/screenshots/26-rollback.png)
