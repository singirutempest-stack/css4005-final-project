variable "prefix" { type = string }
variable "project_id" { type = string }
variable "region" { type = string }
variable "zones" { type = list(string) }
variable "subnet" { type = string }
variable "network_id" { type = string }
variable "db_sa" { type = string }
variable "machine_type" { type = string }
variable "clickhouse_machine_type" { type = string }
variable "clickhouse_required" { type = bool }
variable "bucket" { type = string }
variable "secret_names" { type = map(string) }
variable "password_min_length" { type = number }
variable "password_require_symbol" { type = bool }
variable "backup_retention_days" { type = number }
variable "dns_zone" { type = string }
variable "app_subnet_cidr" { type = string }
variable "db_subnet_cidr" { type = string }

locals {
  image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
  mysql = {
    primary = { zone = var.zones[0], server_id = 1 }
    replica = { zone = var.zones[1], server_id = 2 }
  }
}

# ---------------- fixed private IPs + private DNS ----------------
resource "google_compute_address" "mysql" {
  for_each     = local.mysql
  name         = "${var.prefix}-mysql-${each.key}"
  region       = var.region
  subnetwork   = var.subnet
  address_type = "INTERNAL"
}

resource "google_compute_address" "clickhouse" {
  count        = var.clickhouse_required ? 1 : 0
  name         = "${var.prefix}-clickhouse"
  region       = var.region
  subnetwork   = var.subnet
  address_type = "INTERNAL"
}

resource "google_dns_managed_zone" "db" {
  name       = "${var.prefix}-db"
  dns_name   = var.dns_zone
  visibility = "private"
  private_visibility_config {
    networks {
      network_url = var.network_id
    }
  }
}

# The app always connects to mysql.db.internal. Failover = promote the replica and
# point this record at it (scripts/drill-db-failover.sh). Terraform does not undo that.
resource "google_dns_record_set" "mysql" {
  managed_zone = google_dns_managed_zone.db.name
  name         = "mysql.${var.dns_zone}"
  type         = "A"
  ttl          = 30
  rrdatas      = [google_compute_address.mysql["primary"].address]
  lifecycle {
    ignore_changes = [rrdatas]
  }
}

resource "google_dns_record_set" "mysql_ro" {
  managed_zone = google_dns_managed_zone.db.name
  name         = "mysql-ro.${var.dns_zone}"
  type         = "A"
  ttl          = 30
  rrdatas      = [google_compute_address.mysql["replica"].address]
  lifecycle {
    ignore_changes = [rrdatas]
  }
}

resource "google_dns_record_set" "clickhouse" {
  count        = var.clickhouse_required ? 1 : 0
  managed_zone = google_dns_managed_zone.db.name
  name         = "clickhouse.${var.dns_zone}"
  type         = "A"
  ttl          = 60
  rrdatas      = [google_compute_address.clickhouse[0].address]
}

# ---------------- snapshot schedule on every data disk ----------------
# Hourly is the finest GCP snapshot schedule. RPO 15 min is met by binlogs shipped
# to the bucket every 5 min plus the live replica (ADR-002); snapshots are the
# fast "whole disk" restore path.
resource "google_compute_resource_policy" "snapshots" {
  name   = "${var.prefix}-db-snapshots"
  region = var.region
  snapshot_schedule_policy {
    schedule {
      hourly_schedule {
        hours_in_cycle = 1
        start_time     = "00:00"
      }
    }
    retention_policy {
      max_retention_days    = var.backup_retention_days
      on_source_disk_delete = "KEEP_AUTO_SNAPSHOTS"
    }
    snapshot_properties {
      labels            = { project = var.prefix, kind = "db-data" }
      storage_locations = [var.region]
    }
  }
}

# ---------------- MySQL primary + replica ----------------
resource "google_compute_disk" "mysql_data" {
  for_each = local.mysql
  name     = "${var.prefix}-mysql-${each.key}-data"
  zone     = each.value.zone
  type     = "pd-balanced"
  size     = 20
}

resource "google_compute_disk_resource_policy_attachment" "mysql" {
  for_each = local.mysql
  name     = google_compute_resource_policy.snapshots.name
  disk     = google_compute_disk.mysql_data[each.key].name
  zone     = each.value.zone
}

resource "google_compute_instance" "mysql" {
  for_each     = local.mysql
  name         = "${var.prefix}-mysql-${each.key}"
  zone         = each.value.zone
  machine_type = var.machine_type
  tags         = ["db"]
  labels       = { role = "mysql-${each.key}", tier = "db" }

  boot_disk {
    initialize_params {
      image = local.image
      size  = 20
      type  = "pd-balanced"
    }
  }

  attached_disk {
    source      = google_compute_disk.mysql_data[each.key].id
    device_name = "data"
  }

  network_interface {
    subnetwork = var.subnet
    network_ip = google_compute_address.mysql[each.key].address
    # no access_config => no public IP; egress through Cloud NAT
  }

  service_account {
    email  = var.db_sa
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    startup-script = templatefile("${path.module}/../../templates/mysql.sh.tftpl", {
      role             = each.key
      server_id        = each.value.server_id
      primary_ip       = google_compute_address.mysql["primary"].address
      app_host         = "${cidrhost(var.app_subnet_cidr, 0)}/${cidrnetmask(var.app_subnet_cidr)}"
      db_host          = "${cidrhost(var.db_subnet_cidr, 0)}/${cidrnetmask(var.db_subnet_cidr)}"
      bucket           = var.bucket
      prefix           = var.prefix
      secret_admin     = var.secret_names["mysql_admin"]
      secret_app_rw    = var.secret_names["mysql_app_rw"]
      secret_app_ro    = var.secret_names["mysql_app_ro"]
      secret_repl      = var.secret_names["mysql_repl"]
      secret_monitor   = var.secret_names["mysql_monitor"]
      pw_min_length    = var.password_min_length
      pw_special_count = var.password_require_symbol ? 1 : 0
      backup_retention = var.backup_retention_days
      database         = "recipes"
    })
  }

  allow_stopping_for_update = true

  lifecycle {
    ignore_changes = [metadata["ssh-keys"]]
  }
}

# ---------------- ClickHouse (analytics) ----------------
resource "google_compute_disk" "clickhouse_data" {
  count = var.clickhouse_required ? 1 : 0
  name  = "${var.prefix}-clickhouse-data"
  zone  = var.zones[0]
  type  = "pd-balanced"
  size  = 10
}

resource "google_compute_disk_resource_policy_attachment" "clickhouse" {
  count = var.clickhouse_required ? 1 : 0
  name  = google_compute_resource_policy.snapshots.name
  disk  = google_compute_disk.clickhouse_data[0].name
  zone  = var.zones[0]
}

resource "google_compute_instance" "clickhouse" {
  count        = var.clickhouse_required ? 1 : 0
  name         = "${var.prefix}-clickhouse"
  zone         = var.zones[0]
  machine_type = var.clickhouse_machine_type
  tags         = ["db"]
  labels       = { role = "clickhouse", tier = "db" }

  boot_disk {
    initialize_params {
      image = local.image
      size  = 20
      type  = "pd-balanced"
    }
  }

  attached_disk {
    source      = google_compute_disk.clickhouse_data[0].id
    device_name = "data"
  }

  network_interface {
    subnetwork = var.subnet
    network_ip = google_compute_address.clickhouse[0].address
  }

  service_account {
    email  = var.db_sa
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    startup-script = templatefile("${path.module}/../../templates/clickhouse.sh.tftpl", {
      secret_app   = var.secret_names["clickhouse_app"]
      secret_admin = var.secret_names["clickhouse_admin"]
      database     = "recipes"
    })
  }

  allow_stopping_for_update = true
}

output "primary_name" {
  value = google_compute_instance.mysql["primary"].name
}

output "replica_name" {
  value = google_compute_instance.mysql["replica"].name
}

output "dns_names" {
  value = {
    mysql      = trimsuffix(google_dns_record_set.mysql.name, ".")
    mysql_ro   = trimsuffix(google_dns_record_set.mysql_ro.name, ".")
    clickhouse = var.clickhouse_required ? trimsuffix(google_dns_record_set.clickhouse[0].name, ".") : ""
  }
}
