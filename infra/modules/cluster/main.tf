variable "prefix" { type = string }
variable "project_id" { type = string }
variable "region" { type = string }
variable "zones" { type = list(string) }
variable "subnet" { type = string }
variable "node_sa" { type = string }
variable "server_machine_type" { type = string }
variable "agent_machine_type" { type = string }
variable "agent_spot" { type = bool }
variable "agent_min" { type = number }
variable "agent_max" { type = number }
variable "traffic_pattern" { type = string }
variable "k3s_token_secret" { type = string }
variable "registry_host" { type = string }

locals {
  image       = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
  k3s_channel = "v1.31"
}

# ---------------- k3s server (control plane) ----------------
resource "google_compute_address" "server" {
  name         = "${var.prefix}-k3s-server"
  region       = var.region
  subnetwork   = var.subnet
  address_type = "INTERNAL"
}

resource "google_compute_instance" "server" {
  name         = "${var.prefix}-k3s-server"
  zone         = var.zones[0]
  machine_type = var.server_machine_type
  tags         = ["k3s", "k3s-server"]
  labels       = { role = "k3s-server", tier = "app" }

  boot_disk {
    initialize_params {
      image = local.image
      size  = 20
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = var.subnet
    network_ip = google_compute_address.server.address
  }

  service_account {
    email  = var.node_sa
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
    startup-script = templatefile("${path.module}/../../templates/k3s-server.sh.tftpl", {
      token_secret  = var.k3s_token_secret
      server_ip     = google_compute_address.server.address
      region        = var.region
      registry_host = var.registry_host
      k3s_channel   = local.k3s_channel
    })
  }

  allow_stopping_for_update = true
}

# ---------------- k3s agents: autoscaled, 2 zones ----------------
resource "google_compute_instance_template" "agent" {
  name_prefix  = "${var.prefix}-agent-"
  machine_type = var.agent_machine_type
  tags         = ["k3s", "k3s-agent"]
  labels       = { role = "k3s-agent", tier = "app" }

  disk {
    source_image = local.image
    disk_size_gb = 20
    disk_type    = "pd-balanced"
    auto_delete  = true
    boot         = true
  }

  network_interface {
    subnetwork = var.subnet
  }

  service_account {
    email  = var.node_sa
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  scheduling {
    preemptible                 = var.agent_spot
    provisioning_model          = var.agent_spot ? "SPOT" : "STANDARD"
    automatic_restart           = var.agent_spot ? false : true
    on_host_maintenance         = var.agent_spot ? "TERMINATE" : "MIGRATE"
    instance_termination_action = var.agent_spot ? "STOP" : null # MIGs reject DELETE for Spot
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    startup-script = templatefile("${path.module}/../../templates/k3s-agent.sh.tftpl", {
      token_secret = var.k3s_token_secret
      server_ip    = google_compute_address.server.address
      region       = var.region
      k3s_channel  = local.k3s_channel
    })
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Autohealing: kubelet port answers => node alive. App health is the LB's job.
resource "google_compute_health_check" "kubelet" {
  name                = "${var.prefix}-kubelet"
  check_interval_sec  = 10
  timeout_sec         = 5
  healthy_threshold   = 2
  unhealthy_threshold = 3
  tcp_health_check {
    port = 10250
  }
}

resource "google_compute_region_instance_group_manager" "agents" {
  name                             = "${var.prefix}-agents"
  region                           = var.region
  base_instance_name               = "${var.prefix}-agent"
  distribution_policy_zones        = var.zones
  distribution_policy_target_shape = "EVEN"

  version {
    instance_template = google_compute_instance_template.agent.id
  }

  named_port {
    name = "http"
    port = 30080
  }

  auto_healing_policies {
    health_check      = google_compute_health_check.kubelet.id
    initial_delay_sec = 900 # first boot waits for the k3s server
  }

  update_policy {
    type                         = "PROACTIVE"
    minimal_action               = "REPLACE"
    max_surge_fixed              = 2
    max_unavailable_fixed        = 0
    instance_redistribution_type = "PROACTIVE"
  }

  depends_on = [google_compute_instance.server]
}

# Spiky traffic: target tracking on CPU, scale out fast, scale in slowly
# (at most 1 node per 10 minutes) so a second spike does not hit a cold cluster.
resource "google_compute_region_autoscaler" "agents" {
  name   = "${var.prefix}-agents"
  region = var.region
  target = google_compute_region_instance_group_manager.agents.id

  autoscaling_policy {
    min_replicas    = var.agent_min
    max_replicas    = var.agent_max
    cooldown_period = 120
    mode            = "ON"

    cpu_utilization {
      target = var.traffic_pattern == "steady" ? 0.7 : 0.6
    }

    scale_in_control {
      max_scaled_in_replicas {
        fixed = 1
      }
      time_window_sec = 600
    }

    dynamic "scaling_schedules" {
      for_each = var.traffic_pattern == "scheduled-peaks" ? [1] : []
      content {
        name                  = "weekday-peak"
        min_required_replicas = var.agent_max
        schedule              = "0 8 * * MON-FRI"
        time_zone             = "Asia/Almaty"
        duration_sec          = 36000
      }
    }
  }
}

output "instance_group" {
  value = google_compute_region_instance_group_manager.agents.instance_group
}

output "mig_name" {
  value = google_compute_region_instance_group_manager.agents.name
}

output "server_name" {
  value = google_compute_instance.server.name
}

output "server_ip" {
  value = google_compute_address.server.address
}
