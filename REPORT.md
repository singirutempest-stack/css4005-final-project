# CSS4005 Final Project Report: recipe-book platform

<!-- Lines starting with "Evidence:" name the file from scripts/evidence.sh or the screenshot to put there.
     Replace every TODO with the real value before exporting to PDF. -->

## 0. Cover

| | |
|---|---|
| Student | Tokhtarov Daulet, ID: TODO |
| Course / stream | CSS4005, stream: TODO (ENG-1 or ENG-2) |
| Track | GCP (own project, trial credits) |
| Region and zones | europe-west1, zones europe-west1-b and europe-west1-c |
| Repository | https://github.com/singirutempest-stack/css4005-final-project |
| Demo video | not needed, the platform stays up until the defense |
| Submission date | TODO |

## 1. Variant applied

| Field | My value | Where it is applied (file / screenshot) |
|---|---|---|
| theme | Recipe book | `k8s/app/app.yaml` ConfigMap `APP_NAME=recipe-book`; items are recipes; screenshot 5 |
| resource_prefix | ci-daulet-tokhtarov-8413 | `infra/terraform.tfvars` `prefix`; every resource name; label `project` set in `infra/versions.tf` `default_labels`; evidence/instances.txt |
| vpc_cidr | 10.158.0.0/16 | `infra/terraform.tfvars`; subnets from `cidrsubnet()` in `infra/main.tf`; evidence/subnets.txt |
| traffic_pattern | spiky | `infra/modules/cluster/main.tf` autoscaler (CPU target tracking, slow scale-in); HPA `behavior` in `k8s/app/app.yaml`; `loadtest/spike.js` |
| rpo | 15 min | binlog shipping every 5 min, `infra/templates/mysql.sh.tftpl` section 7; failover drill result in section 7 |
| rto | 30 min | `scripts/drill-db-failover.sh`, `scripts/drill-restore.sh`; timings in section 7 |
| monthly_budget_usd | 40 | `google_billing_budget.cap` in `infra/modules/monitoring/main.tf`; screenshot 23 |
| db_engine | mysql | MySQL 8.0 on VMs, `infra/modules/database`, `infra/templates/mysql.sh.tftpl` |
| clickhouse_required | yes | `google_compute_instance.clickhouse`, `infra/templates/clickhouse.sh.tftpl`, `CLICKHOUSE_URL` built in `deploy/deploy.sh` |
| cluster | k3s-on-autoscaled-vms | `infra/modules/cluster`: k3s server + regional MIG of agents with autoscaler |
| hpa_cpu_target | 60 | `k8s/app/app.yaml` HPA `averageUtilization: 60`; node autoscaler target 0.6; evidence/k8s-hpa.txt |
| password_min_length | 14 | MySQL `validate_password.length=14`; app `PASSWORD_MIN_LENGTH=14`; Terraform passwords length 24; `tests/test_policy.py` |
| password_require_symbol | no | MySQL `special_char_count=0`; app `PASSWORD_REQUIRE_SYMBOL=false`; `random_password special=false` |
| alert_cpu_pct | 80 | `google_monitoring_alert_policy.cpu` threshold 0.8 |
| alert_5xx_per_min | 10 | `google_monitoring_alert_policy.lb_5xx` threshold 10 per 60 s |
| backup_retention_days | 30 | snapshot policy `max_retention_days = 30`; bucket lifecycle deletes `backups/` after 30 days |

## 2. Architecture

### 2.1 Diagram

![architecture](docs/architecture.png)

Source: `docs/architecture.dot`. Requests go Users -> global ALB (HTTPS) -> MIG agents on NodePort 30080 (Traefik) -> recipe-book pods -> `mysql.db.internal` (primary) and `clickhouse.db.internal`. Attachments go to the GCS bucket under `items/`, backups under `backups/`.

### 2.2 Shared responsibility

Google is responsible for the physical data centers, hosts and hypervisor, the network between zones, the global load balancer and its front ends, Cloud NAT, Cloud DNS, disk encryption at rest, Secret Manager, Artifact Registry, Cloud Monitoring and Logging, and the durability of buckets and snapshots.

I am responsible for everything inside the VMs and the project: the Ubuntu images and their patches (unattended-upgrades), k3s and its upgrades, the firewall rules, IAM bindings, the secrets and their rotation, the container image and its CVEs, Kubernetes manifests, TLS settings on the LB, alert thresholds, and cost.

Self-hosting MySQL moves a big block of work from Google to me. With Cloud SQL, Google would install and patch MySQL, take backups, keep binlogs for point-in-time recovery, run a standby in another zone and fail over automatically. Here I install MySQL from a startup script, schedule dumps and binlog shipping myself, set up replication by hand, write the failover script and test the restore. If the backup timer stops, nobody else notices, so I also have to monitor it.

### 2.3 Architecture Decision Records

Five ADRs, each with context, decision, alternatives and consequences:

- [ADR-001 One Cloud NAT for both zones](docs/adr/001-single-cloud-nat.md)
- [ADR-002 MySQL async GTID replication, binlogs every 5 min, manual DNS failover](docs/adr/002-mysql-replication-and-backups.md)
- [ADR-003 k3s server + regional MIG of Spot agents, Traefik NodePort behind a global ALB](docs/adr/003-k3s-on-autoscaled-vms.md)
- [ADR-004 Managed certificate on nip.io, self-signed for the bare IP](docs/adr/004-tls.md)
- [ADR-005 GCP track, and CI deploys over IAP SSH](docs/adr/005-gcp-track-and-ci-access.md)

## 3. Networking

### Subnet plan

GCP subnets are regional, so each tier is one subnet that spans both zones. The zone column shows which VMs sit where.

| Tier | Zone | CIDR | Route table / route |
|---|---|---|---|
| public | b and c (regional) | 10.158.0.0/20 | VPC default route 0.0.0.0/0 -> default internet gateway; not attached to Cloud NAT; no VMs (the ALB runs on Google front ends) |
| app | b: k3s server, 1 agent; c: 1 agent (MIG spreads evenly) | 10.158.16.0/20 | local subnet routes; egress to internet only through Cloud NAT (no external IPs); Private Google Access on |
| db | b: MySQL primary, ClickHouse; c: MySQL replica | 10.158.32.0/20 | local subnet routes; egress through Cloud NAT; Private Google Access on |

Evidence: evidence/subnets.txt, evidence/routes.txt, evidence/nat.txt.

### Firewall rules

| Rule | Source | Port | Why |
|---|---|---|---|
| allow-lb-to-app | 130.211.0.0/22, 35.191.0.0/16 (Google LB and health checks) -> node SA | tcp 30080, 10250 | LB traffic and `/readyz` checks to Traefik; TCP autohealing check on the kubelet |
| allow-k3s-internal | node SA -> node SA | tcp 6443, 10250, 30080; udp 8472 | API server, kubelet, NodePort between nodes, flannel VXLAN |
| allow-app-to-db | node SA -> db SA | tcp 3306, 8123 | app to MySQL and ClickHouse; by service account, not CIDR |
| allow-db-replication | db SA -> db SA | tcp 3306 | replica pulls binlogs from the primary |
| allow-iap-ssh | 35.235.240.0/20 | tcp 22 | SSH only through Identity-Aware Proxy, no public SSH |
| deny-all-ingress | 0.0.0.0/0 | all, priority 65000, logged | explicit default deny |

No rule allows 0.0.0.0/0 inbound. Users reach the platform only through the ALB on 80/443, which lives on Google front ends.

### Second layer

A global network firewall policy `ci-daulet-tokhtarov-8413-db-guard` is attached to the VPC and evaluated before the VPC rules (`network_firewall_policy_enforcement_order = BEFORE_CLASSIC_FIREWALL`). For destinations in the db subnet it allows only app subnet -> 3306/8123, db subnet -> 3306 and IAP -> 22, with action `goto_next`, and denies everything else (logged). So a packet to the database must be allowed by both the policy and a VPC rule. A wrong VPC rule alone cannot open the database. This is the GCP counterpart of a NACL on the DB subnets.

### Evidence

Evidence: evidence/db-isolation-*.log from `scripts/test-db-isolation.sh`: internet -> unreachable, temporary VM in the public subnet -> blocked, k3s server -> open.

## 4. Compute, Linux and the Kubernetes cluster

### Templates and startup scripts

| Role | Terraform resource | Startup script |
|---|---|---|
| k3s server | `google_compute_instance.server` | `infra/templates/k3s-server.sh.tftpl` |
| k3s agent | `google_compute_instance_template.agent` + regional MIG | `infra/templates/k3s-agent.sh.tftpl` |
| MySQL primary / replica | `google_compute_instance.mysql["primary"/"replica"]` | `infra/templates/mysql.sh.tftpl` |
| ClickHouse | `google_compute_instance.clickhouse` | `infra/templates/clickhouse.sh.tftpl` |

Every script is idempotent and runs on every boot. A VM comes up fully configured with no manual steps. The scripts contain no passwords or tokens: they call `gcloud secrets versions access` with the VM's service account.

### Hardening

- Services run as non-root where the software allows it: MySQL runs as `mysql`, ClickHouse as `clickhouse`, the app container as UID 10001 with a read-only root filesystem and all capabilities dropped. k3s and the backup timers run as root because they manage the node and read the MySQL data directory.
- Patching: `unattended-upgrades` enabled on every VM. Images are Ubuntu 24.04 LTS with Shielded VM (secure boot, vTPM, integrity monitoring).
- Open ports: evidence/server-systemctl.txt and evidence/db-systemctl.txt (`ss -tulpn`). MySQL X protocol is turned off (`mysqlx = OFF`).
- Remote access: no VM has an external IP. SSH goes through IAP with OS Login (`enable-oslogin=TRUE`, project SSH keys blocked).

### Cluster

k3s-on-autoscaled-vms: one k3s server (e2-small, zone b, tainted `CriticalAddonsOnly`) and a regional MIG of Spot n1-standard-1 agents spread over zones b and c (min 2, max 3). Each agent reads the join token from Secret Manager and joins at boot. Each node gets `topology.kubernetes.io/zone` from the metadata server.

Evidence: evidence/k8s-nodes.txt (`kubectl get nodes -L topology.kubernetes.io/zone`).

### Workload

- Deployment `recipe-book`: 2 replicas, requests 100m CPU / 160Mi, limits 500m / 384Mi, liveness `/healthz`, readiness `/readyz`, `runAsNonRoot`, UID 10001, `readOnlyRootFilesystem`, seccomp RuntimeDefault. The namespace enforces the `restricted` Pod Security Standard.
- Zone spreading: `topologySpreadConstraints` on `topology.kubernetes.io/zone` with `maxSkew: 1`, `DoNotSchedule` and `nodeTaintsPolicy: Honor`, plus a soft spread by hostname.
- Service `recipe-book` (ClusterIP :80) -> Ingress (Traefik, no host rule) -> Traefik NodePort 30080 -> global ALB.
- ConfigMap `recipe-book-config`: APP_NAME, DB_URL with `${DB_PASSWORD}` placeholder and host `mysql.db.internal`, STORAGE_BACKEND=gcs, BUCKET, password policy values.
- Secret: `deploy/deploy.sh` runs on the k3s server, reads `mysql-app-rw`, `app-secret-key` and `clickhouse-app` from Secret Manager with the node service account into a tmpfs directory, creates `recipe-book-secrets` with `kubectl create secret --dry-run | kubectl apply`, and deletes the tmpfs files. Pods mount it as files (mode 0440, group 10001) and read them through `DB_PASSWORD_FILE`, `SECRET_KEY_FILE`, `CLICKHOUSE_URL_FILE`. A hash of the secret values is a pod annotation, so a password change restarts the pods.

Evidence: evidence/k8s-pods.txt, evidence/k8s-all.txt.

### HPA

`autoscaling/v2` HPA, CPU `averageUtilization: 60`, min 2, max 8. Scale-up has no stabilization window and can double pods every 15 s. Scale-down waits 180 s and removes one pod a minute.

Evidence: evidence/k8s-hpa.txt.

### Rolling update and rollback

`maxUnavailable: 0`, `maxSurge: 1`, `minReadySeconds: 5`, and a `preStop` sleep of 10 s so Traefik stops sending traffic before the old pod exits. The CI deploy of commit `evidence: load test` (ReplicaSet `7cdc64ddcd`) rolled out at 21:42-21:43 UTC while `scripts/probe.sh` was running for the zone drill: 0 failed requests out of 704 (evidence/probe-20261210-214254.log). Rollback: the `rollback` workflow runs `kubectl rollout undo`; the deploy job also runs `rollout undo` by itself if the new pods never get ready.

Evidence: evidence/k8s-rollout.txt (`kubectl rollout history`) and screenshot 26: the `rollback` workflow (run 48663359762, green in 57 s) took the deployment from revision 9 back to the template of revision 8, which then shows up as revision 10.

### Node/zone failure drill

The node drill was done as part of the zone drill (section 13): both agent VMs of zone b were drained and deleted with `gcloud compute instance-groups managed delete-instances` at 21:42:43 UTC. The evicted pods were running again on the zone c agent within about 25 s of the drain. The MIG created two new VMs right away and they were running at 21:45:02, about 2.5 min later. The probe showed 0 failed requests out of 704.

## 5. Load balancing and auto scaling

### LB listeners, health checks and backends

- Forwarding rules: 443 (HTTPS proxy, SSL policy MODERN, TLS 1.2+) and 80 (redirect to HTTPS), one global IP.
- Backend service `ci-daulet-tokhtarov-8413-app`: EXTERNAL_MANAGED, named port `http:30080`, backend = the regional MIG (both zones), balancing mode UTILIZATION 0.8, request logging at 100 %.
- Health check: HTTP `/readyz` on 30080 every 5 s, through Traefik to the pods, so a node is healthy only if the app behind it can reach MySQL and the bucket.

Evidence: evidence/lb-health.txt (`gcloud compute backend-services get-health`).

### Scaling policies

| Level | Policy | Why it fits spiky traffic |
|---|---|---|
| Pods | HPA, 60 % CPU, min 2, max 8, fast up, slow down | spikes are short: new pods start in about 10 s, and keeping them for 3 minutes absorbs a second spike |
| Nodes | MIG autoscaler, target tracking at 60 % CPU, min 2, max 3, cooldown 120 s, scale-in at most 1 VM per 10 min | target tracking adds a node when pods fill the agents; the scale-in limit stops the cluster from shrinking between spikes |

### Load test

Tool: k6, `loadtest/spike.js`. Scenario: 1 min at 5 VUs, jump to 120 VUs in 30 s, hold 4 min, drop to 5, wait 3 min, second spike to 150 VUs. Mix: 60 % list recipes, 20 % create recipe, 20 % password check.

Results (12 min 30 s run, evidence/loadtest-k6.txt): 102 180 requests, 136 req/s on average and about 250 req/s at the peaks on the LB chart, p95 687 ms, p90 513 ms, error rate 0.006 % (6 responses with status 500 or above). Both k6 thresholds passed (p95 < 1000 ms, failures < 1 %). Pods went from 2 to 8 about 25 s after the first spike (21:28:54 to 21:29:19 UTC, CPU 200 % of the 60 % target, evidence/loadtest-hpa.txt). Agents went from 2 to 3: the MIG added `agent-d1h3` at about 21:31:30, roughly 2.5 min after the spike. After the test the pods were back at 2 by 21:43, and the MIG removed the third VM at 21:56, which matches the slow scale-in limit of one VM per 10 minutes.

Evidence: screenshots 10 to 13 (HPA and MIG during the spike, k6 summary, Cloud Monitoring dashboard with LB requests, latency and MIG size).

### Self-healing

- Pod kill (`scripts/drill-pod-kill.sh`): deleted `recipe-book-7cdc64ddcd-6gjdg` at 22:03:51 UTC. The ReplicaSet created the new pod within a second and the deployment was back to 2/2 ready at the next check, at 22:04:37 (each check costs a few seconds of IAP SSH, so the real time is lower). Probe: 0 failed out of 117. Evidence: evidence/drill-pod-kill-20261210-220311.log.
- Node VM termination: done in the zone drill, two agent VMs deleted, the MIG recreated them in about 2.5 min, the LB kept serving (probe: 0 failed out of 704).

### HTTPS

Google-managed certificate for `<ip-with-dashes>.nip.io` plus a self-signed certificate for the bare IP (ADR-004). HTTP redirects to HTTPS. Evidence: evidence/certs.txt, screenshot 5.

## 6. Storage

### Bucket settings

Bucket `ci-daulet-tokhtarov-8413-files`, region europe-west1: uniform bucket-level access, public access prevention `enforced`, versioning on, encryption at rest with Google-managed keys. Lifecycle (from `infra/modules/storage/main.tf`):

```json
{"rule": [
  {"action": {"type": "Delete"}, "condition": {"daysSinceNoncurrentTime": 7, "isLive": false}},
  {"action": {"type": "SetStorageClass", "storageClass": "NEARLINE"}, "condition": {"age": 30, "matchesPrefix": ["items/"], "matchesStorageClass": ["STANDARD"]}},
  {"action": {"type": "Delete"}, "condition": {"age": 30, "matchesPrefix": ["backups/"]}}
]}
```

Evidence: evidence/bucket.txt.

### Signed URLs

`GET /api/items/{id}/attachment/url` returns a V4 signed URL valid for 300 s. On the VM there is no private key, so the app signs through the IAM signBlob API as the node service account (it has `iam.serviceAccountTokenCreator` on itself only).

Evidence: evidence/signed-url.txt: HTTP 200 right away, HTTP 400 (ExpiredToken) after 310 s.

### DB data disk

MySQL and ClickHouse data live on separate pd-balanced disks (`device_name = data`) mounted at `/var/lib/mysql` and `/var/lib/clickhouse`; the OS is on the boot disk. All disks are encrypted at rest with Google-managed keys. Snapshot policy `ci-daulet-tokhtarov-8413-db-snapshots`: hourly, kept 30 days, kept even if the disk is deleted.

Evidence: evidence/disks.txt, evidence/snapshots.txt.

## 7. Self-hosted database

### Engine, versions, placement

MySQL 8.0 (Ubuntu 24.04 package, `8.0.46-0ubuntu0.24.04.6`), primary `ci-daulet-tokhtarov-8413-mysql-primary` in europe-west1-b, replica `...-mysql-replica` in europe-west1-c, both e2-small with a 20 GB data disk.

### Replication

GTID auto-position, ROW binlogs, `sync_binlog=1`, the replica is `super_read_only`. The replica connects as `repl` (allowed only from the db subnet).

Evidence: evidence/db-replication.txt (`SHOW REPLICA STATUS`: both threads Yes, Seconds_Behind_Source 0, Auto_Position 1), replication lag chart from the dashboard.

### ClickHouse

The app writes an event row to `recipes.events` (ts, action, item_id, owner) on every create, update, delete and attach, through `CLICKHOUSE_URL` (user `analytics`, only database `recipes`, only from 10.0.0.0/8). The `default` user is limited to localhost. Example query:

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
| monitor | localhost | PROCESS, REPLICATION CLIENT, SELECT | used by Ops Agent only |

`app_rw` keeps CREATE/ALTER/INDEX because the template app creates its table at startup. With migrations run as `admin` these could be removed.

Evidence: evidence/db-roles.txt and evidence/db-denied.txt from `scripts/test-db-roles.sh`. The users only exist for the app subnet, so the script runs the mysql client as a short-lived pod in k3s:

```
as app_rw: DROP TABLE recipes.items
ERROR 1142 (42000) at line 1: DROP command denied to user 'app_rw'@'10.158.16.8' for table 'items'
as app_ro: INSERT INTO recipes.items(title) VALUES ('x')
ERROR 1142 (42000) at line 1: INSERT command denied to user 'app_ro'@'10.158.16.8' for table 'items'
```

The same two users can still run `SELECT COUNT(*) FROM recipes.items` (20 593 rows at that moment).

### Password policy

`component_validate_password`: length 14, policy MEDIUM, mixed case 1, number 1, special characters 0 (variant: symbol not required), persisted with `SET PERSIST`.

Evidence: evidence/db-weak-password.txt (`CREATE USER ... IDENTIFIED BY 'recipes2026'` -> ERROR 1819), evidence/password-api.txt (`/api/admin/check-password` returns `ok: false` for the same password). CI test: `tests/test_policy.py` checks that the generator settings in `infra/modules/secrets/main.tf` always produce passwords that pass the policy.

### Backups and RPO

| Layer | Schedule | Where | Kept |
|---|---|---|---|
| Disk snapshots | hourly | GCS-backed snapshots, europe-west1 | 30 days |
| mysqldump of `recipes` | every 6 h (systemd timer) | `gs://...-files/backups/mysql/full/` | 30 days (lifecycle) |
| Binlogs | every 5 min (systemd timer, FLUSH + upload) | `gs://...-files/backups/mysql/binlog/<host>/` | 30 days |
| Replica | continuous | zone c | live |

RPO 15 min is met two ways. While the replica lives, data loss is the replication lag (seconds). If both nodes are lost, restore = latest dump + binlogs, losing at most about 10 minutes (5 minute timer plus the currently open binlog).

Evidence: evidence/bucket-backups.txt, `systemctl list-timers` in evidence/db-systemctl.txt.

### Restore test

`scripts/drill-restore.sh`: newest dump from the bucket, streamed into a fresh database `recipes_restore` on the replica VM (with binlog off), row counts compared with the live database, then dropped.

Result: 14 s for 20 593 rows (all rows of the live table), RTO target 1800 s. The dump `20261210T215438Z.sql.gz` (141 KiB) was taken with `systemctl start mysql-backup-full` 40 s before the test, right after the load test filled the table. Evidence: evidence/drill-restore-20261210-215514.log.

### Failover drill

`scripts/drill-db-failover.sh`, with a writer creating one recipe per second through the LB:

1. Stop the primary VM (simulated zone or host failure).
2. On the replica: `STOP REPLICA; RESET REPLICA ALL; SET PERSIST super_read_only=OFF, read_only=OFF`.
3. Move `mysql.db.internal` to the replica IP (Cloud DNS, TTL 30 s).
4. `kubectl rollout restart deployment/recipe-book` so pools reconnect.
5. Wait for the first successful write through the LB.

Result (22:15 UTC, evidence/drill-db-failover-*.log):

- Downtime from stopping the primary to the first successful write through the LB: 66 s. RTO target 1800 s: met.
- The writer made 51 attempts, 1 failed with a timeout.
- Data loss: writes 23 to 36 of the writer are missing on the new primary, while 1 to 22 and 37 to 52 are there. The GTID sets confirm it: after the drill the old primary had executed transactions `...2004:1-20641` and the new primary only `...2004:1-20628`, so exactly 13 transactions (13 acknowledged inserts, about 14 s of traffic) exist only on the old primary. In time that is far below the 15 min RPO, but it is not zero, and the reason matters more than the number.

Why: `gcloud compute instances stop --async` only asks the VM to shut down. MySQL on the old primary kept running for several more seconds, while the script had already promoted the replica (6 s after T0) and the app pods still had open connections to the old address. Those pods kept writing to the old primary, which had no replica anymore, until it really stopped: the lost rows are `drill recipe 23` to `35`, written from 22:15:42 to 22:16:02, up to 36 s after T0. Their ids 20616 to 20628 were later given to other rows on the new primary, so merging them back by hand would have meant renumbering. This is a split brain on a small scale. The drill script also had a bug: `comm` got numerically sorted input and stopped, so it never printed the lost-write count. I counted the gap on the new primary and with the GTID sets, and fixed the sort order in the script.

What I would change: fence first, promote second. The script should wait until the old primary VM is `TERMINATED` (or block port 3306 on it with a firewall rule) before it runs `STOP REPLICA` on the replica. With semi-synchronous replication the acknowledged writes would also exist on the replica at the moment of failure.

After the drill `scripts/db-switchback.sh` started the old primary, found its extra transactions with `GTID_SUBTRACT`, reseeded it from the new primary (consistent `mysqldump --set-gtid-purged=ON`), made it a replica, and then did a planned switchover back so the roles match Terraform again. That planned switchover froze writes for 80 s and lost nothing, because the script waits until the primary VM has every GTID of the replica VM before it promotes it (screenshot 25).

### Self-hosted vs managed

| Aspect | Self-hosted (this project) | Managed (Cloud SQL) |
|---|---|---|
| Backups | I wrote timers for dumps and binlogs and a snapshot policy; I have to check they run | automated daily backups and PITR from binlogs, one setting |
| Patching | unattended-upgrades for the OS; MySQL minor versions come with apt; major upgrades are my job | Google patches in a maintenance window I choose |
| Failover | async replica, scripted manual failover, 66 s in the drill, 13 acknowledged writes lost without fencing, rebuild of the old primary by a second script | HA standby in another zone, automatic failover in about a minute |
| Monitoring | Ops Agent MySQL receiver, my own alert on replica lag | built-in metrics and Query Insights |
| Cost | 2 x e2-small + 2 x 20 GB disks, about 30 USD a month | db-custom-1-3840 with HA and 20 GB SSD is about 105 USD a month at the us-central1 list price (HA vCPU 0.0826 USD/h, HA memory 0.014 USD/GiB-h, HA SSD about 0.34 USD/GB-month); europe-west1 is a bit higher |
| Effort | about 15 hours to build, debug and test (the bind-address bug alone took an hour) | minutes to create |

Conclusion: Cloud SQL is the better choice for a real team without a DBA: HA failover and PITR are hard to get right and easy to break silently. Self-hosting makes sense when the engine or its configuration is not offered as a service (for example ClickHouse here), when there are strict cost limits at very small sizes, or when the team already operates databases on VMs.

## 8. Identity and secrets

### Service accounts

| Account | Can do | Cannot do |
|---|---|---|
| `...-node` (k3s server and agents) | read 4 secrets: k3s-token, mysql-app-rw, clickhouse-app, app-secret-key; pull from the project's Artifact Registry repo; read and write objects under `items/` only (IAM condition); read bucket metadata; sign blobs as itself (signed URLs); write logs and metrics | read DB admin/replication passwords; touch `backups/`; push images; any compute or IAM admin action |
| `...-db` (MySQL, ClickHouse) | read the 7 DB secrets; read and write `backups/` only; write logs and metrics | anything under `items/`; read app secret key or k3s token; pull images |
| `...-ci` (GitHub Actions via WIF) | push to the Artifact Registry repo; IAP tunnel; OS Admin Login; compute viewer; act as the node account (needed for OS Login on those VMs) | read any secret; change infrastructure; reach other repositories' tokens (WIF condition `assertion.repository == "<owner>/<repo>"`) |

No service account key exists. Evidence: evidence/iam-sa.txt, evidence/iam-policy.txt.

### Secrets

All in Secret Manager: `mysql-admin`, `mysql-app-rw`, `mysql-app-ro`, `mysql-repl`, `mysql-monitor`, `clickhouse-app`, `clickhouse-admin`, `app-secret-key` (48 chars), `k3s-token`. Values come from Terraform `random_password`.

- VMs read them at boot with `gcloud secrets versions access` and write them to `/etc/mysql/platform-secrets/*` (dir 0700, files 0400, root) or `/etc/rancher/k3s/cluster-token` (0400). ClickHouse only stores SHA-256 hashes.
- Pods get them from a Kubernetes Secret built at deploy time (section 4), mounted read-only, mode 0440 owned by group 10001 (the app user).

Evidence: evidence/secrets.txt, `ls -l` of the secret directories.

### No secrets in git, images, user data or outputs

- gitleaks scans the full history on every push (screenshot 4).
- Startup scripts only contain secret names (see `terraform state show` of an instance: metadata has no passwords).
- Trivy image scan includes secret scanning; the Dockerfile copies only `app/`.
- `infra/outputs.tf` has no passwords; only secret names. Terraform state does hold the generated values and the self-signed TLS key. State is in `gs://ci-daulet-tokhtarov-8413-tfstate`: private, uniform access, public access prevention, versioning, readable only by me.

### Rotation plan for app_rw

1. Add a new secret version: `gcloud secrets versions add ...-mysql-app-rw --data-file=-`.
2. On the primary, as admin: `ALTER USER 'app_rw'@'10.158.16.0/255.255.240.0' IDENTIFIED BY '<new>' RETAIN CURRENT PASSWORD;` Both passwords work now (MySQL 8 dual password).
3. Re-run the deploy workflow. `deploy.sh` rebuilds the Kubernetes Secret, the secret hash annotation changes, pods roll one by one with the new password. No downtime.
4. `ALTER USER 'app_rw'@'...' DISCARD OLD PASSWORD;`
5. Disable the old secret version.

Rotation performed: no. The steps above are the plan; dual passwords make it safe to run during the defense if needed.

## 9. Containers and CI/CD

### Image

Multi-stage Dockerfile from the template: dependencies in a venv in the build stage, runtime on `python:3.12-slim` with `apt-get upgrade`, non-root user 10001, HEALTHCHECK. Registry: Artifact Registry `europe-west1-docker.pkg.dev/<project>/ci-daulet-tokhtarov-8413/recipe-book`, `immutable_tags = true`, tag = full git SHA, cleanup keeps the last 15. Trivy fails the build on fixable CRITICAL CVEs.

Evidence: evidence/registry.txt, Trivy report artifact.

### Pipeline stages

`.github/workflows/ci.yml`: test (ruff, pytest) and secrets-scan (gitleaks) and iac (terraform fmt, validate, shellcheck, Trivy config) in parallel -> image (build, Trivy, push on main) -> deploy (main only).

Evidence: screenshot of a green run (run 7, all five jobs green, 3 min 38 s). Two real runs were blocked by checks, both on main, both before anything was deployed:

- Run 4: Trivy config failed on KSV-0041 (CRITICAL): the kube-state-metrics ClusterRole could read Secrets. Fixed by dropping `secrets` from the role and passing an explicit `--resources` list.
- Run 48658965887: shellcheck failed on a new drill script (SC1083, an unquoted `{...}` in a jsonpath argument). `image` and `deploy` were skipped. Fixed by quoting the argument.

### Deploy and rollback

The deploy job copies `deploy/` and `k8s/` to the k3s server over IAP and runs `deploy.sh deploy <image> <sha> <prefix> <bucket>`. It applies the manifests and runs `kubectl rollout status --timeout=300s`. If readiness never passes, it runs `rollout undo` and the job fails. A smoke test then checks that the LB serves the new SHA on `/info`.

Rollback evidence: screenshot 26 and evidence/k8s-rollout.txt.

### CI cloud authentication

GitHub OIDC token -> Workload Identity Federation provider (condition: only my repository) -> short-lived token for `...-ci`. Nothing long-lived is stored in GitHub; the repository Variables hold only names and IDs. Reason: a leaked JSON key works from anywhere until someone deletes it, a WIF token lasts one hour and only works for this repository.

## 10. Security checks: findings table

| Check | Tool | Finding | Severity | Status (fixed / accepted + why) |
|---|---|---|---|---|
| Secret scan | gitleaks (full history, CI) | no leaks (evidence/ci/gitleaks.sarif has an empty results list) | n/a | passing |
| Image scan | Trivy image (CI) | Debian 13.8 base: 170 OS package CVEs (0 critical, 47 high, 55 medium, 68 low); Python packages: 12 (0 critical, 0 high, 10 medium, 2 low). evidence/ci/trivy-image.txt | up to HIGH | accepted: the gate fails only on fixable CRITICAL, there are none; the HIGH ones are in base packages without a fixed Debian version yet, `apt-get upgrade` in the Dockerfile picks fixes up on the next build |
| IaC scan | Trivy config (CI) | KSV-0041 CRITICAL: kube-state-metrics could read Secrets (run 4) | CRITICAL | fixed: role without `secrets` |
| IaC scan | Trivy config (CI) | GCP-0029 / GCP-0076: subnets without VPC flow logs | LOW / MEDIUM | accepted: flow logs cost money per GB; firewall and db-guard deny rules are logged instead |
| IaC scan | Trivy config (CI) | KSV-0109 HIGH, KSV-01010 MEDIUM: ConfigMap keys look like secrets (`PASSWORD_MIN_LENGTH`, `SIGNED_URL_TTL`) | HIGH | accepted: false positive, these are policy numbers; real secrets are in a Secret |
| IaC scan | Trivy config (CI) | KSV-0013: image without a tag in the manifest | MEDIUM | accepted: `deploy.sh` replaces the image with the full git SHA at deploy time |
| IaC scan | Trivy config (CI) | 32 findings on the monitoring stack (Grafana, Prometheus, kube-state-metrics): no `allowPrivilegeEscalation: false`, no `drop: ALL`, writable root FS, no CPU limit | up to HIGH | accepted for now: internal tools without a Service exposed to the LB; next step is the same securityContext as the app |
| IaC scan | Trivy config | GCP-0033, GCP-0034, GCP-0066: disks and bucket without a customer-managed key (CMEK) | LOW | accepted: Google-managed AES-256 keys; CMEK adds KMS cost and key management not needed here |
| Password policy | MySQL validate_password, app checker, `tests/test_policy.py` | weak password rejected at DB and API; generator always meets policy | n/a | passing |
| Network review | manual | no inbound 0.0.0.0/0 except LB 80/443; DB only from app SA; second layer on db subnet | n/a | ok |
| Storage review | manual | public access prevention enforced, uniform access, versioning, encryption at rest | n/a | ok |
| IAM review | manual | no SA keys; secrets per SA; bucket access by prefix; CI has no secret access | n/a | ok; `iam.serviceAccountUser` for CI on the node SA is broader than ideal, accepted because OS Login requires it |
| TLS | manual + SSL Labs (nip.io name) | TLS 1.2+, MODERN profile, HTTP redirects | n/a | ok; self-signed for the bare IP accepted (ADR-004) |

## 11. Infrastructure as Code

### Module structure

```
infra/
  versions.tf  variables.tf  main.tf  outputs.tf  terraform.tfvars
  modules/ network  iam  secrets  storage  database  cluster  lb  monitoring
  templates/ k3s-server.sh.tftpl  k3s-agent.sh.tftpl  mysql.sh.tftpl  clickhouse.sh.tftpl
```

State: GCS backend `gs://ci-daulet-tokhtarov-8413-tfstate/platform`, created by `scripts/bootstrap.sh`. GCS locks the state during apply. The bucket is private and versioned, so a broken state can be rolled back to an older generation. Variant values live in `infra/terraform.tfvars` with no secrets.

### fmt and validate in CI

Job `iac`: `terraform fmt -check -recursive` and `terraform init -backend=false && terraform validate`. Evidence: screenshots 4 and 19 (the `iac` job green, and blocked).

### Reproducibility

The first full `terraform apply` into an empty project created everything in one run; the MySQL VMs and their data disks were later rebuilt with `terraform apply -replace` after the bind-address fix, and the new VMs came up configured with no manual steps (replication Yes/Yes, lag 0). A CI deploy takes about 3 to 3.5 min from push to the smoke test (runs 7 and later). `terraform destroy` will be timed at teardown after grading.

## 12. Monitoring and logging

### Dashboards

- Cloud Monitoring dashboard `ci-daulet-tokhtarov-8413 platform` (Terraform): LB requests by class, 5xx per minute, p95 latency, VM CPU and memory, MIG size, MySQL replica lag, MySQL connected threads, disk usage.
- Grafana `recipe-book (k3s)` (`k8s/monitoring/recipe-book-dashboard.json`): app requests per route, p95 latency, 5xx rate, items, DB up, HPA replicas, pod restarts, pod CPU vs request, ready pods per zone.

Evidence: screenshots 7 and 13 of the Cloud Monitoring dashboard. Grafana has no public endpoint; it is opened with `kubectl -n monitoring port-forward svc/grafana 3000` through the k3s server.

### Alerts

| Alert | Threshold | Source |
|---|---|---|
| VM CPU | > 80 % for 2 min | compute.googleapis.com/instance/cpu/utilization |
| LB 5xx | > 10 per minute for 1 min | loadbalancing.googleapis.com/https/request_count, class 500 |
| p95 latency | > 1000 ms for 5 min | loadbalancing.googleapis.com/https/total_latencies |
| Site unreachable | uptime check on /healthz fails for 2 min | uptime check through the LB |
| MySQL replica lag | > 60 s for 2 min | Ops Agent mysql.replica.time_behind_source (PromQL) |
| Disk usage | > 80 % for 5 min | agent.googleapis.com/disk/percent_used |

All notify the email channel. Firing and resolving happened for real during the project (times in UTC, the console shows UTC+5):

- VM CPU > 80 %: during the load test on the k3s server (21:31:04 to 21:31:35, 21:42:43 to 21:45:01), on ClickHouse (21:36:39 to 21:39:37) and on the MySQL primary (21:38:02 to 21:39:08).
- LB 5xx > 10/min: 20:45:35 to 20:46:29 and 21:02:35 to 21:04:30, while MySQL only listened on 127.0.0.1 and the app pods could not connect. Root cause: a `umask 077` in the startup script made our config file unreadable for mysqld, and Ubuntu's own `mysqld.cnf`, read after ours, set `bind-address = 127.0.0.1` again. Both are fixed in `infra/templates/mysql.sh.tftpl`.
- Site unreachable: 20:18:56 to 21:08:50, from the first deploy until that MySQL fix.

The disk alert also fired at 20:23 to 20:27 on the snap `/dev/loop*` devices, which are always 100 % full. The filter now excludes them, but those early incidents stay open until they auto-close. Evidence: alert emails and screenshot 14.

### Centralized logs

The Ops Agent on every node ships `/var/log/pods/*/*/*.log`, strips the CRI prefix and parses the JSON. MySQL error and slow logs are shipped from the DB VMs. The LB logs every request with a trace id; the app uses the same id (`X-Cloud-Trace-Context`) as `request_id`.

Saved query (Logs Explorer), step 1, find the LB entry:

```
resource.type="http_load_balancer"
httpRequest.requestUrl:"/api/items"
```

Step 2, take the trace id from the `trace` field (`projects/<p>/traces/<ID>`) and find the app log line:

```
jsonPayload.request_id="<ID>"
```

Evidence: screenshot 24, the same lookup done with `gcloud logging read`: the LB entry has trace `14dac1973a90c33915d5be397c93e5bf` and the app log line for `GET /api/items` carries the same `request_id`.

## 13. High availability, Well-Architected and cost

### Zone-failure drill results

`scripts/drill-zone.sh europe-west1-b` ran at 21:41 UTC, right after the load test, so zone b had two agents (`lr1n` and the scaled-out `d1h3`) and 8 app pods were running. Timeline:

- 21:41:42 cordon and drain of both zone b agents; by 21:42:43 every app pod was running on `agent-nbjt` in zone c (the new pods were about 25 s old).
- 21:42:43 both VMs deleted from the MIG. The MIG started two replacement VMs at once; they were running at 21:45:02 (about 2.5 min).
- At the same time the CI deploy of the previous commit rolled the app to a new ReplicaSet, so the drill also covered a rolling update on a single remaining node.
- `scripts/probe.sh` hit `/readyz` through the LB from 21:42:55 for 16 minutes: 704 requests, 0 failed, longest outage 0 s.

The replacements both landed in zone b, because zone c still had `nbjt` and the MIG keeps the zones even. The autoscaler then removed one of them at 21:56, back to 2 agents. One gap: the probe started 12 s after the drain had finished, so the drain itself is covered only by the CI smoke test and the uptime check, which did not alert. Evidence: evidence/drill-zone-20261210-214110.log, evidence/probe-20261210-214254.log.

Note: the k3s server and the MySQL primary are also in zone b. The drill removes only the agents; a real loss of zone b would also need the DB failover (section 7), and the control plane would be down until the server VM is back (ADR-003).

### Well-Architected review

Framework: Google Cloud Architecture Framework, read through the six AWS Well-Architected pillars used in the course.

- Operational excellence: the whole platform is Terraform plus idempotent startup scripts, deploys go through CI with readiness gating and automatic rollback, drills are scripts that write logs into `evidence/`.
- Security: no public IPs, IAP-only SSH, firewall chained by service account plus a deny-by-default policy on the db subnet, per-role service accounts with prefix-scoped bucket access, Secret Manager, WIF instead of keys, gitleaks and Trivy in CI, restricted Pod Security.
- Reliability: two zones for agents and for MySQL, HPA min 2 with zone spreading, MIG autohealing, LB health check on `/readyz`, replica plus three backup layers, tested restore and failover (section 7). Weak spots: single k3s server, manual DB failover.
- Performance efficiency: pods scale in seconds on CPU, nodes in minutes; ClickHouse takes analytics writes off MySQL; attachments are downloaded straight from GCS with signed URLs instead of through the app.
- Cost optimization: Spot agents, one NAT, small machine types sized to the quota, lifecycle to Nearline and deletion of old backups and versions, budget alert at 40 USD with credits excluded.
- Sustainability: europe-west1 has a high share of carbon-free energy; agents scale in when idle; the platform is torn down after grading.

### Cost

Estimate from list prices, 24/7 for one month, europe-west1 (rounded):

| Item | Qty | Approx. USD/month |
|---|---|---|
| e2-small (k3s server, MySQL x2, ClickHouse) | 4 | ~54 |
| n1-standard-1 Spot agents | 2 (up to 3) | ~16 |
| pd-balanced boot 6 x 20 GB + data 50 GB | 170 GB | ~19 |
| Global LB forwarding rules | 2 | ~18 |
| Cloud NAT (per VM-hour) + data | 6 VMs | ~6 |
| Snapshots, Secret Manager, DNS, Artifact Registry, logs | | ~4 |
| Total | | ~117 |

24/7 cost is about 3 times the 40 USD cap. The platform does not run 24/7: it runs only while I build, test and demo. Actual spend for the project period: covered by the trial credits, see Billing > Reports for the final number. Budget `ci-daulet-tokhtarov-8413 monthly cap`: 40 USD, alerts at 50 %, 90 %, 100 % and forecast 100 %.

Optimizations applied or planned:

1. Applied: k3s agents on Spot VMs (about 70 % cheaper than on-demand).
2. Applied: one regional Cloud NAT instead of one per zone (ADR-001).
3. Applied: bucket lifecycle (Nearline after 30 days, delete noncurrent versions after 7 days, delete backups after 30 days) and Artifact Registry cleanup.
4. Applied: machine types sized to need (e2-small, 20 GB disks).
5. Planned, to fit 24/7 under 40 USD: stop the DB tier and set the MIG to 0 outside working hours with a scheduled job, or run ClickHouse on the replica VM, and use e2-micro for the k3s server.

### Teardown proof

Planned right after grading: `terraform -chdir=infra destroy`, then `gcloud storage rm -r gs://ci-daulet-tokhtarov-8413-tfstate`, and screenshots of Compute Engine, VPC networks and Cloud Storage with no resources carrying the prefix.

## 14. Reflection

### Hardest problem

TODO in your own words. Candidates: getting an AWS account activated (ended in the switch to GCP, ADR-005); fitting the platform into the 12 vCPU trial quota; making the replica install the password component while it is read-only.

### What I would do differently or next

- Three k3s servers with embedded etcd, once the quota allows.
- Automatic MySQL failover (orchestrator or MySQL Router) instead of the script.
- Point-in-time restore from the shipped binlogs as part of the restore drill.
- Real domain with Cloud DNS and a managed certificate, no nip.io.
- Database migrations as `admin`, then remove CREATE/ALTER from `app_rw`.

### Sources and tools used

- Course template repository weeebdev-edu/css4005-final-project and the final-project assignment, rubric and report template.
- Google Cloud docs: Cloud NAT, network firewall policies, regional MIGs and autoscaler, external Application LB, managed certificates, Workload Identity Federation, Ops Agent MySQL integration, snapshot schedules.
- k3s docs (installation, config file, Traefik HelmChartConfig), Kubernetes docs (HPA v2, topology spread constraints).
- MySQL 8.0 reference manual: GTID replication, validate_password, dual passwords.
- ClickHouse docs: Debian install, users.xml.
- k6 docs.
- AI assistant: Claude (Anthropic) was used to draft Terraform, scripts, manifests and this report. TODO: describe in your own words what you checked and changed.

## Appendix: screenshots

Times in the terminal screenshots are UTC. The Cloud console shows UTC+5.

| # | What it shows | Section |
|---|---|---|
| 1 | `terraform output`: LB IP, nip.io URL, bucket, DB host names, secret names (names only) | 11 |
| 2 | k3s nodes with their zone label | 4 |
| 3 | `SHOW REPLICA STATUS` on the replica: IO and SQL threads Yes, lag 0 | 7 |
| 4 | Green CI run 7: test, secrets-scan, iac, image, deploy | 9 |
| 5, 6 | The app through the LB and `/readyz` with db and storage checks | 5 |
| 7 | Cloud Monitoring dashboard before the load test | 12 |
| 8 | The five alert policies | 12 |
| 9 | `scripts/test-db-isolation.sh`: internet and public tier blocked, app tier open | 3 |
| 10, 11 | HPA 2 to 8 pods, MIG adds a third agent | 5 |
| 12, 13 | k6 summary and the dashboard during the load test | 5 |
| 14 | Alerts that fired and resolved | 12 |
| 15 | `app_rw` DROP and `app_ro` INSERT denied with ERROR 1142 | 7 |
| 16 | Restore drill: 20 593 rows in 14 s | 7 |
| 17 | Probe during the zone drill: 704 requests, 0 failed | 13 |
| 18 | Pod kill with the probe running | 5 |
| 19 | CI run blocked by shellcheck, image and deploy skipped | 9 |
| 20, 21, 22 | DB failover: 66 s downtime, the gap in the writer's rows, the 13 errant GTIDs and rows on the old primary | 7 |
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
