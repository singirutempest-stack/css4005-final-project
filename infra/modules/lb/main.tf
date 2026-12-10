variable "prefix" { type = string }
variable "instance_group" { type = string }

# Global external Application Load Balancer -> MIG (k3s agents) -> Traefik NodePort 30080.
resource "google_compute_global_address" "lb" {
  name = "${var.prefix}-lb-ip"
}

locals {
  # No domain bought for the course: <ip>.nip.io resolves to the LB IP, which is
  # enough for a Google-managed certificate (ADR-004).
  hostname = "${replace(google_compute_global_address.lb.address, ".", "-")}.nip.io"
}

resource "google_compute_health_check" "readyz" {
  name                = "${var.prefix}-readyz"
  check_interval_sec  = 5
  timeout_sec         = 3
  healthy_threshold   = 2
  unhealthy_threshold = 2
  http_health_check {
    port         = 30080
    request_path = "/readyz"
  }
  log_config {
    enable = true
  }
}

resource "google_compute_backend_service" "app" {
  name                            = "${var.prefix}-app"
  load_balancing_scheme           = "EXTERNAL_MANAGED"
  protocol                        = "HTTP"
  port_name                       = "http"
  timeout_sec                     = 30
  connection_draining_timeout_sec = 30
  health_checks                   = [google_compute_health_check.readyz.id]

  backend {
    group           = var.instance_group
    balancing_mode  = "UTILIZATION"
    max_utilization = 0.8
    capacity_scaler = 1.0
  }

  # LB request logs (with trace id) for the request_id walk-through
  log_config {
    enable      = true
    sample_rate = 1.0
  }
}

resource "google_compute_url_map" "https" {
  name            = "${var.prefix}-https"
  default_service = google_compute_backend_service.app.id
}

resource "google_compute_url_map" "http_redirect" {
  name = "${var.prefix}-http-redirect"
  default_url_redirect {
    https_redirect         = true
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
    strip_query            = false
  }
}

# Two certificates on the proxy: the managed one is served for the nip.io name;
# the self-signed one answers requests to the bare IP (browser warning, documented).
resource "google_compute_managed_ssl_certificate" "nipio" {
  name = "${var.prefix}-nipio"
  managed {
    domains = [local.hostname]
  }
}

resource "tls_private_key" "self" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "self" {
  private_key_pem       = tls_private_key.self.private_key_pem
  validity_period_hours = 24 * 90
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
  ip_addresses          = [google_compute_global_address.lb.address]
  subject {
    common_name  = google_compute_global_address.lb.address
    organization = "recipe-book (CSS4005)"
  }
}

resource "google_compute_ssl_certificate" "self" {
  name_prefix = "${var.prefix}-self-"
  private_key = tls_private_key.self.private_key_pem
  certificate = tls_self_signed_cert.self.cert_pem
  lifecycle {
    create_before_destroy = true
  }
}

resource "google_compute_ssl_policy" "modern" {
  name            = "${var.prefix}-tls"
  profile         = "MODERN"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_target_https_proxy" "app" {
  name             = "${var.prefix}-https"
  url_map          = google_compute_url_map.https.id
  ssl_certificates = [google_compute_managed_ssl_certificate.nipio.id, google_compute_ssl_certificate.self.id]
  ssl_policy       = google_compute_ssl_policy.modern.id
}

resource "google_compute_target_http_proxy" "redirect" {
  name    = "${var.prefix}-http"
  url_map = google_compute_url_map.http_redirect.id
}

resource "google_compute_global_forwarding_rule" "https" {
  name                  = "${var.prefix}-https"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.lb.id
  port_range            = "443"
  target                = google_compute_target_https_proxy.app.id
}

resource "google_compute_global_forwarding_rule" "http" {
  name                  = "${var.prefix}-http"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.lb.id
  port_range            = "80"
  target                = google_compute_target_http_proxy.redirect.id
}

output "ip" {
  value = google_compute_global_address.lb.address
}

output "hostname" {
  value = local.hostname
}

output "url_map_name" {
  value = google_compute_url_map.https.name
}

output "backend_service_name" {
  value = google_compute_backend_service.app.name
}
