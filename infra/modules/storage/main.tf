variable "prefix" { type = string }
variable "region" { type = string }
variable "backup_retention_days" { type = number }

# Attachments (items/) and database backups (backups/) share one private bucket.
# Encryption at rest: Google-managed AES-256 keys (default, cannot be turned off).
resource "google_storage_bucket" "files" {
  name                        = "${var.prefix}-files"
  location                    = var.region
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = true # teardown proof must leave nothing behind

  versioning {
    enabled = true
  }

  # Old versions of overwritten/deleted objects go away after 7 days.
  lifecycle_rule {
    condition {
      days_since_noncurrent_time = 7
      with_state                 = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }

  # Attachments older than 30 days are rarely opened: move them to Nearline.
  lifecycle_rule {
    condition {
      age                   = 30
      matches_prefix        = ["items/"]
      matches_storage_class = ["STANDARD"]
    }
    action {
      type          = "SetStorageClass"
      storage_class = "NEARLINE"
    }
  }

  # Backups older than the variant retention are deleted.
  lifecycle_rule {
    condition {
      age            = var.backup_retention_days
      matches_prefix = ["backups/"]
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_artifact_registry_repository" "images" {
  repository_id = var.prefix
  location      = var.region
  format        = "DOCKER"
  description   = "recipe-book images, tagged with the git SHA"

  docker_config {
    immutable_tags = true
  }

  cleanup_policies {
    id     = "keep-last-15"
    action = "KEEP"
    most_recent_versions {
      keep_count = 15
    }
  }
  cleanup_policies {
    id     = "delete-old"
    action = "DELETE"
    condition {
      older_than = "1209600s" # 14 days
    }
  }
}

output "bucket" {
  value = google_storage_bucket.files.name
}

output "registry_id" {
  value = google_artifact_registry_repository.images.repository_id
}

output "registry_url" {
  value = "${var.region}-docker.pkg.dev/${google_artifact_registry_repository.images.project}/${google_artifact_registry_repository.images.repository_id}"
}
