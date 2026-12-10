variable "prefix" { type = string }
variable "project_id" { type = string }
variable "region" { type = string }
variable "github_repo" { type = string }
variable "bucket" { type = string }
variable "registry_id" { type = string }
variable "node_secret_ids" { type = map(string) }
variable "db_secret_ids" { type = map(string) }

# ---------------- service accounts (no keys are ever created) ----------------
resource "google_service_account" "node" {
  account_id   = "${var.prefix}-node"
  display_name = "k3s nodes (server + agents)"
}

resource "google_service_account" "db" {
  account_id   = "${var.prefix}-db"
  display_name = "MySQL and ClickHouse VMs"
}

resource "google_service_account" "ci" {
  account_id   = "${var.prefix}-ci"
  display_name = "GitHub Actions via Workload Identity Federation"
}

# ---------------- shared: logs and metrics out ----------------
locals {
  telemetry_roles = ["roles/logging.logWriter", "roles/monitoring.metricWriter"]
}

resource "google_project_iam_member" "node_telemetry" {
  for_each = toset(local.telemetry_roles)
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.node.email}"
}

resource "google_project_iam_member" "db_telemetry" {
  for_each = toset(local.telemetry_roles)
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.db.email}"
}

# ---------------- node SA: its own secrets, its image, its bucket prefix ----------------
resource "google_secret_manager_secret_iam_member" "node" {
  for_each  = var.node_secret_ids
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.node.email}"
}

resource "google_artifact_registry_repository_iam_member" "node_pull" {
  project    = var.project_id
  location   = var.region
  repository = var.registry_id
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.node.email}"
}

# Read/write only objects under items/ (IAM condition on the object name).
resource "google_storage_bucket_iam_member" "node_items" {
  bucket = var.bucket
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.node.email}"
  condition {
    title      = "items-prefix-only"
    expression = "resource.name.startsWith(\"projects/_/buckets/${var.bucket}/objects/items/\")"
  }
}

# /readyz calls bucket.exists(): needs storage.buckets.get, which objectUser lacks.
resource "google_storage_bucket_iam_member" "node_bucket_meta" {
  bucket = var.bucket
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${google_service_account.node.email}"
}

# V4 signed URLs on a VM are signed through IAM signBlob as the node SA itself.
resource "google_service_account_iam_member" "node_sign_self" {
  service_account_id = google_service_account.node.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.node.email}"
}

# ---------------- db SA: db secrets, backups/ prefix ----------------
resource "google_secret_manager_secret_iam_member" "db" {
  for_each  = var.db_secret_ids
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.db.email}"
}

resource "google_storage_bucket_iam_member" "db_backups" {
  bucket = var.bucket
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.db.email}"
  condition {
    title      = "backups-prefix-only"
    expression = "resource.name.startsWith(\"projects/_/buckets/${var.bucket}/objects/backups/\")"
  }
}

resource "google_storage_bucket_iam_member" "db_bucket_meta" {
  bucket = var.bucket
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${google_service_account.db.email}"
}

# ---------------- CI: push images, reach the k3s server through IAP ----------------
resource "google_artifact_registry_repository_iam_member" "ci_push" {
  project    = var.project_id
  location   = var.region
  repository = var.registry_id
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.ci.email}"
}

resource "google_project_iam_member" "ci" {
  for_each = toset([
    "roles/iap.tunnelResourceAccessor", # IAP TCP tunnel to port 22
    "roles/compute.osAdminLogin",       # OS Login with sudo on the k3s server
    "roles/compute.viewer",             # gcloud compute ssh looks the instance up
  ])
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.ci.email}"
}

# OS Login into a VM that runs as the node SA requires actAs on that SA.
resource "google_service_account_iam_member" "ci_act_as_node" {
  service_account_id = google_service_account.node.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.ci.email}"
}

# ---------------- Workload Identity Federation for GitHub Actions ----------------
# Deleted pools stay reserved for 30 days, so a random suffix keeps
# "terraform destroy && terraform apply" working.
resource "random_id" "pool" {
  byte_length = 2
}

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "${substr(var.prefix, 0, 19)}-gh-${random_id.pool.hex}"
  display_name              = "GitHub Actions"
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github"
  display_name                       = "GitHub OIDC"
  attribute_mapping = {
    "google.subject"       = "assertion.sub"
    "attribute.repository" = "assertion.repository"
    "attribute.ref"        = "assertion.ref"
  }
  # Only this repository can exchange tokens.
  attribute_condition = "assertion.repository == \"${var.github_repo}\""
  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account_iam_member" "ci_wif" {
  service_account_id = google_service_account.ci.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${var.github_repo}"
}

output "node_sa_email" {
  value = google_service_account.node.email
}

output "db_sa_email" {
  value = google_service_account.db.email
}

output "ci_sa_email" {
  value = google_service_account.ci.email
}

output "wif_provider" {
  value = google_iam_workload_identity_pool_provider.github.name
}
