# CSS4005 Final Project Report: recipe-book platform

<!-- Lines starting with "Evidence:" name the file from scripts/evidence.sh or the screenshot to put there.
     Replace every TODO with the real number or screenshot before exporting to PDF. -->

## 0. Cover

| | |
|---|---|
| Student | Tokhtarov Daulet, ID: TODO |
| Course / stream | CSS4005, stream: TODO (ENG-1 or ENG-2) |
| Track | GCP (own project, trial credits) |
| Region and zones | europe-west1, zones europe-west1-b and europe-west1-c |
| Repository | TODO public GitHub link |
| Demo video | TODO (only if torn down before the defense) |
| Submission date | TODO |

## 1. Variant applied

| Field | My value | Where it is applied (file / screenshot) |
|---|---|---|
| theme | Recipe book | `k8s/app/app.yaml` ConfigMap `APP_NAME=recipe-book`; items are recipes; screenshot of `/` |
| resource_prefix | ci-daulet-tokhtarov-8413 | `infra/terraform.tfvars` `prefix`; every resource name; label `project` set in `infra/versions.tf` `default_labels`; evidence/instances.txt |
| vpc_cidr | 10.158.0.0/16 | `infra/terraform.tfvars`; subnets from `cidrsubnet()` in `infra/main.tf`; evidence/subnets.txt |
| traffic_pattern | spiky | `infra/modules/cluster/main.tf` autoscaler (CPU target tracking, slow scale-in); HPA `behavior` in `k8s/app/app.yaml`; `loadtest/spike.js` |
| rpo | 15 min | binlog shipping every 5 min, `infra/templates/mysql.sh.tftpl` section 7; failover drill result in section 7 |
| rto | 30 min | `scripts/drill-db-failover.sh`, `scripts/drill-restore.sh`; timings in section 7 |
| monthly_budget_usd | 40 | `google_billing_budget.cap` in `infra/modules/monitoring/main.tf`; screenshot of Billing > Budgets |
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

`maxUnavailable: 0`, `maxSurge: 1`, `minReadySeconds: 5`, and a `preStop` sleep of 10 s so Traefik stops sending traffic before the old pod exits. During a deploy `scripts/probe.sh` showed TODO failed requests out of TODO. Rollback: the `rollback` workflow runs `kubectl rollout undo`.

Evidence: evidence/k8s-rollout.txt (`kubectl rollout history`), screenshot of the rollback workflow run.

### Node/zone failure drill

See section 13 for the zone drill. Node drill: TODO (time) deleted one agent VM with `gcloud compute instance-groups managed delete-instances`; pods moved to the other node in TODO s; the MIG created a new VM in TODO min; probe showed TODO failed requests.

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

Results: TODO peak RPS, p95 TODO ms, error rate TODO %. Pods went from 2 to TODO, agents from 2 to TODO, and back to 2/2 after TODO min.

Evidence: screenshots of the Grafana dashboard (requests, p95, HPA replicas, pods per zone) and of the Cloud Monitoring dashboard (LB requests, MIG size) during the test; k6 summary output.

### Self-healing

- Pod kill: `kubectl -n recipe delete pod <pod>`; the ReplicaSet created a new pod in TODO s; probe: TODO failed requests.
- Node VM termination: `gcloud compute instances delete <agent>`; the MIG recreated it in TODO min; LB kept serving (probe: TODO failed).

### HTTPS

Google-managed certificate for `<ip-with-dashes>.nip.io` plus a self-signed certificate for the bare IP (ADR-004). HTTP redirects to HTTPS. Evidence: evidence/certs.txt, browser screenshot with the lock icon.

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

MySQL 8.0 (Ubuntu 24.04 package, TODO exact version from `mysql --version`), primary `ci-daulet-tokhtarov-8413-mysql-primary` in europe-west1-b, replica `...-mysql-replica` in europe-west1-c, both e2-small with a 20 GB data disk.

### Replication

GTID auto-position, ROW binlogs, `sync_binlog=1`, the replica is `super_read_only`. The replica connects as `repl` (allowed only from the db subnet).

Evidence: evidence/db-replication.txt (`SHOW REPLICA STATUS`: both threads Yes, Seconds_Behind_Source TODO), replication lag chart from the dashboard.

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

Evidence: evidence/db-roles.txt and screenshots of the denied statements. Commands (on the primary through IAP):

```bash
mysql -h mysql.db.internal -u app_rw -p"$(...)" -e 'DROP TABLE recipes.items'
mysql -h mysql.db.internal -u app_ro -p"$(...)" -e "INSERT INTO recipes.items(title) VALUES ('x')"
```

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

Result: TODO s for TODO rows, RTO target 1800 s. Backup age at test time: TODO min.

### Failover drill

`scripts/drill-db-failover.sh`, with a writer creating one recipe per second through the LB:

1. Stop the primary VM (simulated zone or host failure).
2. On the replica: `STOP REPLICA; RESET REPLICA ALL; SET PERSIST super_read_only=OFF, read_only=OFF`.
3. Move `mysql.db.internal` to the replica IP (Cloud DNS, TTL 30 s).
4. `kubectl rollout restart deployment/recipe-book` so pools reconnect.
5. Wait for the first successful write through the LB.

Result: downtime TODO s (RTO 1800 s). Acknowledged writes missing after failover: TODO (RPO 15 min). Evidence: evidence/drill-db-failover-*.log.

### Self-hosted vs managed

| Aspect | Self-hosted (this project) | Managed (Cloud SQL) |
|---|---|---|
| Backups | I wrote timers for dumps and binlogs and a snapshot policy; I have to check they run | automated daily backups and PITR from binlogs, one setting |
| Patching | unattended-upgrades for the OS; MySQL minor versions come with apt; major upgrades are my job | Google patches in a maintenance window I choose |
| Failover | async replica, scripted manual failover, about TODO s in the drill, rebuild of the old primary by hand | HA standby in another zone, automatic failover in about a minute |
| Monitoring | Ops Agent MySQL receiver, my own alert on replica lag | built-in metrics and Query Insights |
| Cost | 2 x e2-small + 2 x 20 GB disks, about 30 USD a month | db-custom-1-3840 HA in europe-west1 is about TODO USD a month (Pricing Calculator) |
| Effort | about TODO hours to build and test | minutes to create |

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

- gitleaks scans the full history on every push (green run screenshot).
- Startup scripts only contain secret names (see `terraform state show` of an instance: metadata has no passwords).
- Trivy image scan includes secret scanning; the Dockerfile copies only `app/`.
- `infra/outputs.tf` has no passwords; only secret names. Terraform state does hold the generated values and the self-signed TLS key. State is in `gs://ci-daulet-tokhtarov-8413-tfstate`: private, uniform access, public access prevention, versioning, readable only by me.

### Rotation plan for app_rw

1. Add a new secret version: `gcloud secrets versions add ...-mysql-app-rw --data-file=-`.
2. On the primary, as admin: `ALTER USER 'app_rw'@'10.158.16.0/255.255.240.0' IDENTIFIED BY '<new>' RETAIN CURRENT PASSWORD;` Both passwords work now (MySQL 8 dual password).
3. Re-run the deploy workflow. `deploy.sh` rebuilds the Kubernetes Secret, the secret hash annotation changes, pods roll one by one with the new password. No downtime.
4. `ALTER USER 'app_rw'@'...' DISCARD OLD PASSWORD;`
5. Disable the old secret version.

Rotation performed: TODO (yes/no, date, evidence).

## 9. Containers and CI/CD

### Image

Multi-stage Dockerfile from the template: dependencies in a venv in the build stage, runtime on `python:3.12-slim` with `apt-get upgrade`, non-root user 10001, HEALTHCHECK. Registry: Artifact Registry `europe-west1-docker.pkg.dev/<project>/ci-daulet-tokhtarov-8413/recipe-book`, `immutable_tags = true`, tag = full git SHA, cleanup keeps the last 15. Trivy fails the build on fixable CRITICAL CVEs.

Evidence: evidence/registry.txt, Trivy report artifact.

### Pipeline stages

`.github/workflows/ci.yml`: test (ruff, pytest) and secrets-scan (gitleaks) and iac (terraform fmt, validate, shellcheck, Trivy config) in parallel -> image (build, Trivy, push on main) -> deploy (main only).

Evidence: screenshot of a green run; screenshot of a run blocked by a check (TODO: which one, e.g. a fake key committed on a branch and caught by gitleaks, or a ruff error).

### Deploy and rollback

The deploy job copies `deploy/` and `k8s/` to the k3s server over IAP and runs `deploy.sh deploy <image> <sha> <prefix> <bucket>`. It applies the manifests and runs `kubectl rollout status --timeout=300s`. If readiness never passes, it runs `rollout undo` and the job fails. A smoke test then checks that the LB serves the new SHA on `/info`.

Rollback evidence: TODO screenshot of the rollback workflow and `kubectl rollout history` before and after.

### CI cloud authentication

GitHub OIDC token -> Workload Identity Federation provider (condition: only my repository) -> short-lived token for `...-ci`. Nothing long-lived is stored in GitHub; the repository Variables hold only names and IDs. Reason: a leaked JSON key works from anywhere until someone deletes it, a WIF token lasts one hour and only works for this repository.

## 10. Security checks: findings table

| Check | Tool | Finding | Severity | Status (fixed / accepted + why) |
|---|---|---|---|---|
| Secret scan | gitleaks (full history, CI) | TODO (expected: none) | TODO | TODO |
| Image scan | Trivy image (CI) | TODO from trivy-image artifact | TODO | TODO |
| IaC scan | Trivy config (CI) | TODO from trivy-config artifact, e.g. VMs use the `cloud-platform` scope | TODO | accepted: access is limited by IAM roles on dedicated service accounts, scopes are a legacy second control |
| IaC scan | Trivy config | TODO e.g. no CMEK on bucket/disks | TODO | accepted: Google-managed AES-256 keys; CMEK adds KMS cost and key management not needed here |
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

Job `iac`: `terraform fmt -check -recursive` and `terraform init -backend=false && terraform validate`. Evidence: screenshot of the job.

### Reproducibility

`terraform destroy` took TODO min, `terraform apply` took TODO min, the site answered `/readyz` TODO min after apply finished (VM startup scripts), and the CI deploy took TODO min. Evidence: terminal output with `time`.

## 12. Monitoring and logging

### Dashboards

- Cloud Monitoring dashboard `ci-daulet-tokhtarov-8413 platform` (Terraform): LB requests by class, 5xx per minute, p95 latency, VM CPU and memory, MIG size, MySQL replica lag, MySQL connected threads, disk usage.
- Grafana `recipe-book (k3s)` (`k8s/monitoring/recipe-book-dashboard.json`): app requests per route, p95 latency, 5xx rate, items, DB up, HPA replicas, pod restarts, pod CPU vs request, ready pods per zone.

Evidence: screenshots of both.

### Alerts

| Alert | Threshold | Source |
|---|---|---|
| VM CPU | > 80 % for 2 min | compute.googleapis.com/instance/cpu/utilization |
| LB 5xx | > 10 per minute for 1 min | loadbalancing.googleapis.com/https/request_count, class 500 |
| p95 latency | > 1000 ms for 5 min | loadbalancing.googleapis.com/https/total_latencies |
| Site unreachable | uptime check on /healthz fails for 2 min | uptime check through the LB |
| MySQL replica lag | > 60 s for 2 min | Ops Agent mysql.replica.time_behind_source (PromQL) |
| Disk usage | > 80 % for 5 min | agent.googleapis.com/disk/percent_used |

All notify the email channel. Firing and resolving: TODO (for example, the CPU alert during the load test, or stop the replica's SQL thread for 3 minutes to fire the lag alert, then start it). Evidence: the two emails and the incident page.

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

Evidence: screenshots of both entries with the same id.

## 13. High availability, Well-Architected and cost

### Zone-failure drill results

`scripts/drill-zone.sh europe-west1-b` with `scripts/probe.sh` running: drained and deleted every agent in zone b at TODO. Pods were rescheduled to zone c in TODO s. The LB stopped sending traffic to zone b after TODO s. Probe: TODO requests, TODO failed, longest outage TODO s. The autoscaler restored 2 agents (one per zone) in TODO min. Evidence: evidence/drill-zone-*.log, evidence/probe-*.log.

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

Pricing Calculator estimate, 24/7 for one month, europe-west1 (TODO: replace with the exported calculator link and numbers):

| Item | Qty | Approx. USD/month |
|---|---|---|
| e2-small (k3s server, MySQL x2, ClickHouse) | 4 | ~54 |
| n1-standard-1 Spot agents | 2 (up to 3) | ~16 |
| pd-balanced boot 6 x 20 GB + data 50 GB | 170 GB | ~19 |
| Global LB forwarding rules | 2 | ~18 |
| Cloud NAT (per VM-hour) + data | 6 VMs | ~6 |
| Snapshots, Secret Manager, DNS, Artifact Registry, logs | | ~4 |
| Total | | ~117 |

24/7 cost is about 3 times the 40 USD cap. The platform does not run 24/7: it runs only while I build, test and demo. Actual spend for the project period: TODO USD (Billing > Reports, credits excluded). Budget `ci-daulet-tokhtarov-8413 monthly cap`: 40 USD, alerts at 50 %, 90 %, 100 % and forecast 100 %.

Optimizations applied or planned:

1. Applied: k3s agents on Spot VMs (about 70 % cheaper than on-demand).
2. Applied: one regional Cloud NAT instead of one per zone (ADR-001).
3. Applied: bucket lifecycle (Nearline after 30 days, delete noncurrent versions after 7 days, delete backups after 30 days) and Artifact Registry cleanup.
4. Applied: machine types sized to need (e2-small, 20 GB disks).
5. Planned, to fit 24/7 under 40 USD: stop the DB tier and set the MIG to 0 outside working hours with a scheduled job, or run ClickHouse on the replica VM, and use e2-micro for the k3s server.

### Teardown proof

TODO after grading: `terraform -chdir=infra destroy` output and screenshots of Compute Engine, VPC networks and Cloud Storage showing no resources with the prefix.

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
