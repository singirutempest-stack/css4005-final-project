variable "prefix" { type = string }
variable "region" { type = string }
variable "subnets" { type = map(string) }
variable "node_sa" { type = string }
variable "db_sa" { type = string }

locals {
  # Google front ends: health checks and the external Application LB proxies.
  google_lb_ranges = ["130.211.0.0/22", "35.191.0.0/16"]
  # Identity-Aware Proxy TCP forwarding (our only SSH path, no public IPs anywhere).
  iap_range = ["35.235.240.0/20"]
}

resource "google_compute_network" "vpc" {
  name                    = "${var.prefix}-vpc"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
  # Network firewall policy is evaluated BEFORE the classic VPC rules, so a packet
  # to the db subnet must pass both layers (see db_guard below).
  network_firewall_policy_enforcement_order = "BEFORE_CLASSIC_FIREWALL"
}

resource "google_compute_subnetwork" "this" {
  for_each                 = var.subnets
  name                     = "${var.prefix}-${each.key}"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = each.value
  private_ip_google_access = true

  dynamic "log_config" {
    for_each = each.key == "db" ? [1] : []
    content {
      aggregation_interval = "INTERVAL_5_MIN"
      flow_sampling        = 0.5
      metadata             = "INCLUDE_ALL_METADATA"
    }
  }
}

# One Cloud NAT for the region. It is a managed, zone-redundant service, so a single
# gateway already covers both zones (ADR-001).
resource "google_compute_router" "router" {
  name    = "${var.prefix}-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "${var.prefix}-nat"
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  dynamic "subnetwork" {
    for_each = { for k, v in google_compute_subnetwork.this : k => v if k != "public" }
    content {
      name                    = subnetwork.value.id
      source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
    }
  }

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ---------------- classic VPC firewall rules (layer 1) ----------------
# Nothing is reachable from 0.0.0.0/0. The only internet entry point is the
# external Application LB on 80/443, which lives on Google front ends, not in this VPC.

resource "google_compute_firewall" "deny_all_ingress" {
  name      = "${var.prefix}-deny-all-ingress"
  network   = google_compute_network.vpc.id
  direction = "INGRESS"
  priority  = 65000
  deny {
    protocol = "all"
  }
  source_ranges = ["0.0.0.0/0"]
  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

resource "google_compute_firewall" "lb_to_app" {
  name                    = "${var.prefix}-allow-lb-to-app"
  network                 = google_compute_network.vpc.id
  direction               = "INGRESS"
  priority                = 1000
  source_ranges           = local.google_lb_ranges
  target_service_accounts = [var.node_sa]
  allow {
    protocol = "tcp"
    ports    = ["30080", "10250"] # traefik NodePort; kubelet port only for MIG autohealing TCP check
  }
}

resource "google_compute_firewall" "iap_ssh" {
  name          = "${var.prefix}-allow-iap-ssh"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = local.iap_range
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_firewall" "app_internal" {
  name                    = "${var.prefix}-allow-k3s-internal"
  network                 = google_compute_network.vpc.id
  direction               = "INGRESS"
  priority                = 1000
  source_service_accounts = [var.node_sa]
  target_service_accounts = [var.node_sa]
  allow {
    protocol = "tcp"
    ports    = ["6443", "10250", "30080"] # API server, kubelet, NodePort between nodes
  }
  allow {
    protocol = "udp"
    ports    = ["8472"] # flannel VXLAN pod network
  }
}

resource "google_compute_firewall" "app_to_db" {
  name                    = "${var.prefix}-allow-app-to-db"
  network                 = google_compute_network.vpc.id
  direction               = "INGRESS"
  priority                = 1000
  source_service_accounts = [var.node_sa]
  target_service_accounts = [var.db_sa]
  allow {
    protocol = "tcp"
    ports    = ["3306", "8123"] # MySQL, ClickHouse HTTP
  }
}

resource "google_compute_firewall" "db_replication" {
  name                    = "${var.prefix}-allow-db-replication"
  network                 = google_compute_network.vpc.id
  direction               = "INGRESS"
  priority                = 1000
  source_service_accounts = [var.db_sa]
  target_service_accounts = [var.db_sa]
  allow {
    protocol = "tcp"
    ports    = ["3306"]
  }
}

# ---------------- network firewall policy (layer 2, db subnet only) ----------------
# Deny by default for the db subnet. Allowed flows only "goto_next", so they still
# have to match a classic rule above. Both layers must agree.

resource "google_compute_network_firewall_policy" "db_guard" {
  name        = "${var.prefix}-db-guard"
  description = "Second layer for the db tier: deny everything except app->db, db<->db and IAP SSH"
}

resource "google_compute_network_firewall_policy_association" "db_guard" {
  name              = "${var.prefix}-db-guard"
  firewall_policy   = google_compute_network_firewall_policy.db_guard.id
  attachment_target = google_compute_network.vpc.id
}

resource "google_compute_network_firewall_policy_rule" "db_from_app" {
  firewall_policy = google_compute_network_firewall_policy.db_guard.name
  priority        = 1000
  direction       = "INGRESS"
  action          = "goto_next"
  rule_name       = "app-to-db"
  match {
    src_ip_ranges  = [var.subnets["app"]]
    dest_ip_ranges = [var.subnets["db"]]
    layer4_configs {
      ip_protocol = "tcp"
      ports       = ["3306", "8123"]
    }
  }
}

resource "google_compute_network_firewall_policy_rule" "db_from_db" {
  firewall_policy = google_compute_network_firewall_policy.db_guard.name
  priority        = 1010
  direction       = "INGRESS"
  action          = "goto_next"
  rule_name       = "db-to-db"
  match {
    src_ip_ranges  = [var.subnets["db"]]
    dest_ip_ranges = [var.subnets["db"]]
    layer4_configs {
      ip_protocol = "tcp"
      ports       = ["3306"]
    }
  }
}

resource "google_compute_network_firewall_policy_rule" "db_from_iap" {
  firewall_policy = google_compute_network_firewall_policy.db_guard.name
  priority        = 1020
  direction       = "INGRESS"
  action          = "goto_next"
  rule_name       = "iap-ssh"
  match {
    src_ip_ranges  = local.iap_range
    dest_ip_ranges = [var.subnets["db"]]
    layer4_configs {
      ip_protocol = "tcp"
      ports       = ["22"]
    }
  }
}

resource "google_compute_network_firewall_policy_rule" "db_deny_rest" {
  firewall_policy = google_compute_network_firewall_policy.db_guard.name
  priority        = 2000
  direction       = "INGRESS"
  action          = "deny"
  rule_name       = "deny-all-to-db"
  enable_logging  = true
  match {
    src_ip_ranges  = ["0.0.0.0/0"]
    dest_ip_ranges = [var.subnets["db"]]
    layer4_configs {
      ip_protocol = "all"
    }
  }
}

output "network_id" {
  value = google_compute_network.vpc.id
}

output "network_name" {
  value = google_compute_network.vpc.name
}

output "subnet_ids" {
  value = { for k, v in google_compute_subnetwork.this : k => v.id }
}
