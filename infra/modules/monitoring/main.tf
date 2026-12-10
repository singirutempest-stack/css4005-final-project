variable "prefix" { type = string }
variable "project_id" { type = string }
variable "alert_email" { type = string }
variable "alert_cpu_pct" { type = number }
variable "alert_5xx_per_min" { type = number }
variable "lb_ip" { type = string }
variable "url_map_name" { type = string }
variable "mig_name" { type = string }
variable "billing_account_id" { type = string }
variable "monthly_budget_usd" { type = number }
# The lag metric exists only after the Ops Agent on the replica has reported once,
# and Monitoring rejects a PromQL alert on an unknown metric. Enable on the second apply.
variable "replica_lag_alert" {
  type    = bool
  default = false
}

locals {
  vm_filter = "resource.type = \"gce_instance\" AND metadata.user_labels.project = \"${var.prefix}\""
  lb_filter = "resource.type = \"https_lb_rule\" AND resource.label.url_map_name = \"${var.url_map_name}\""
}

resource "google_monitoring_notification_channel" "email" {
  display_name = "${var.prefix} email"
  type         = "email"
  labels = {
    email_address = var.alert_email
  }
}

# ---------------- alert 1: CPU above the variant threshold ----------------
resource "google_monitoring_alert_policy" "cpu" {
  display_name          = "${var.prefix} VM CPU > ${var.alert_cpu_pct}%"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "CPU utilization > ${var.alert_cpu_pct}% for 2 min"
    condition_threshold {
      filter          = "${local.vm_filter} AND metric.type = \"compute.googleapis.com/instance/cpu/utilization\""
      comparison      = "COMPARISON_GT"
      threshold_value = var.alert_cpu_pct / 100
      duration        = "120s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MEAN"
      }
    }
  }
  alert_strategy {
    auto_close = "1800s"
  }
}

# ---------------- alert 2: 5xx per minute above the variant threshold ----------------
resource "google_monitoring_alert_policy" "lb_5xx" {
  display_name          = "${var.prefix} LB 5xx > ${var.alert_5xx_per_min}/min"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "5xx responses per minute"
    condition_threshold {
      filter          = "${local.lb_filter} AND metric.type = \"loadbalancing.googleapis.com/https/request_count\" AND metric.label.response_code_class = 500"
      comparison      = "COMPARISON_GT"
      threshold_value = var.alert_5xx_per_min
      duration        = "60s"
      aggregations {
        alignment_period     = "60s"
        per_series_aligner   = "ALIGN_DELTA"
        cross_series_reducer = "REDUCE_SUM"
      }
    }
  }
  alert_strategy {
    auto_close = "1800s"
  }
}

# ---------------- alert 3: p95 latency ----------------
resource "google_monitoring_alert_policy" "latency" {
  display_name          = "${var.prefix} LB p95 latency > 1s"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "p95 total latency > 1000 ms for 5 min"
    condition_threshold {
      filter          = "${local.lb_filter} AND metric.type = \"loadbalancing.googleapis.com/https/total_latencies\""
      comparison      = "COMPARISON_GT"
      threshold_value = 1000
      duration        = "300s"
      aggregations {
        alignment_period     = "60s"
        per_series_aligner   = "ALIGN_DELTA"
        cross_series_reducer = "REDUCE_PERCENTILE_95"
      }
    }
  }
}

# ---------------- alert 4: site down (uptime check through the LB) ----------------
resource "google_monitoring_uptime_check_config" "healthz" {
  display_name = "${var.prefix} /healthz via LB"
  timeout      = "10s"
  period       = "60s"
  http_check {
    path         = "/healthz"
    port         = 443
    use_ssl      = true
    validate_ssl = false # bare IP is served the self-signed cert
  }
  monitored_resource {
    type = "uptime_url"
    labels = {
      project_id = var.project_id
      host       = var.lb_ip
    }
  }
}

resource "google_monitoring_alert_policy" "uptime" {
  display_name          = "${var.prefix} site unreachable"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "uptime check failing"
    condition_threshold {
      filter          = "metric.type = \"monitoring.googleapis.com/uptime_check/check_passed\" AND resource.type = \"uptime_url\" AND metric.label.check_id = \"${google_monitoring_uptime_check_config.healthz.uptime_check_id}\""
      comparison      = "COMPARISON_GT"
      threshold_value = 1
      duration        = "120s"
      aggregations {
        alignment_period     = "60s"
        per_series_aligner   = "ALIGN_NEXT_OLDER"
        cross_series_reducer = "REDUCE_COUNT_FALSE"
        group_by_fields      = ["resource.label.host"]
      }
    }
  }
}

# ---------------- alert 5: MySQL replication lag (Ops Agent metric, PromQL) ----------------
resource "google_monitoring_alert_policy" "replication_lag" {
  count                 = var.replica_lag_alert ? 1 : 0
  display_name          = "${var.prefix} MySQL replica lag > 60s"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "seconds behind source"
    condition_prometheus_query_language {
      query    = "max(workload_googleapis_com:mysql_replica_time_behind_source{monitored_resource=\"gce_instance\"}) > 60"
      duration = "120s"
    }
  }
}

# ---------------- alert 6: disk usage ----------------
resource "google_monitoring_alert_policy" "disk" {
  display_name          = "${var.prefix} disk > 80%"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email.id]
  conditions {
    display_name = "disk used percent"
    condition_threshold {
      filter          = "${local.vm_filter} AND metric.type = \"agent.googleapis.com/disk/percent_used\" AND metric.label.state = \"used\" AND NOT metric.label.device = starts_with(\"/dev/loop\")"
      comparison      = "COMPARISON_GT"
      threshold_value = 80
      duration        = "300s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MEAN"
      }
    }
  }
}

# ---------------- dashboard (as code) ----------------
locals {
  # helper: one line chart tile
  tile = {
    for k, v in {
      lb_requests  = { t = "LB requests/s by response class", f = "${local.lb_filter} AND metric.type=\"loadbalancing.googleapis.com/https/request_count\"", a = "ALIGN_RATE", r = "REDUCE_SUM", g = ["metric.label.response_code_class"] }
      lb_5xx       = { t = "LB 5xx per minute", f = "${local.lb_filter} AND metric.type=\"loadbalancing.googleapis.com/https/request_count\" AND metric.label.response_code_class=500", a = "ALIGN_DELTA", r = "REDUCE_SUM", g = [] }
      lb_p95       = { t = "LB latency p95 (ms)", f = "${local.lb_filter} AND metric.type=\"loadbalancing.googleapis.com/https/total_latencies\"", a = "ALIGN_DELTA", r = "REDUCE_PERCENTILE_95", g = [] }
      vm_cpu       = { t = "VM CPU utilization", f = "${local.vm_filter} AND metric.type=\"compute.googleapis.com/instance/cpu/utilization\"", a = "ALIGN_MEAN", r = "REDUCE_NONE", g = [] }
      vm_mem       = { t = "VM memory used %", f = "${local.vm_filter} AND metric.type=\"agent.googleapis.com/memory/percent_used\" AND metric.label.state=\"used\"", a = "ALIGN_MEAN", r = "REDUCE_NONE", g = [] }
      mig_size     = { t = "k3s agents in the MIG", f = "resource.type=\"instance_group\" AND resource.label.instance_group_name=\"${var.mig_name}\" AND metric.type=\"compute.googleapis.com/instance_group/size\"", a = "ALIGN_MEAN", r = "REDUCE_SUM", g = [] }
      mysql_lag    = { t = "MySQL replica lag (s)", f = "${local.vm_filter} AND metric.type=\"workload.googleapis.com/mysql.replica.time_behind_source\"", a = "ALIGN_MAX", r = "REDUCE_NONE", g = [] }
      mysql_conn   = { t = "MySQL threads connected", f = "${local.vm_filter} AND metric.type=\"workload.googleapis.com/mysql.threads\" AND metric.label.kind=\"connected\"", a = "ALIGN_MEAN", r = "REDUCE_NONE", g = [] }
      disk_used    = { t = "Disk used %", f = "${local.vm_filter} AND metric.type=\"agent.googleapis.com/disk/percent_used\" AND metric.label.state=\"used\" AND NOT metric.label.device = starts_with(\"/dev/loop\")", a = "ALIGN_MEAN", r = "REDUCE_NONE", g = [] }
    } : k => {
      title = v.t
      xyChart = {
        dataSets = [{
          plotType = "LINE"
          timeSeriesQuery = {
            timeSeriesFilter = {
              filter = v.f
              aggregation = {
                alignmentPeriod    = "60s"
                perSeriesAligner   = v.a
                crossSeriesReducer = v.r
                groupByFields      = v.g
              }
            }
          }
        }]
      }
    }
  }
  tile_order = ["lb_requests", "lb_5xx", "lb_p95", "vm_cpu", "vm_mem", "mig_size", "mysql_lag", "mysql_conn", "disk_used"]
}

resource "google_monitoring_dashboard" "platform" {
  dashboard_json = jsonencode({
    displayName = "${var.prefix} platform"
    mosaicLayout = {
      columns = 12
      tiles = [for i, k in local.tile_order : {
        xPos   = (i % 3) * 4
        yPos   = floor(i / 3) * 4
        width  = 4
        height = 4
        widget = local.tile[k]
      }]
    }
  })
}

# ---------------- budget alert at the variant cap ----------------
resource "google_billing_budget" "cap" {
  count           = var.billing_account_id == "" ? 0 : 1
  billing_account = var.billing_account_id
  display_name    = "${var.prefix} monthly cap"

  budget_filter {
    projects = ["projects/${var.project_id}"]
    # trial credits would hide real spend: track the gross cost against the cap
    credit_types_treatment = "EXCLUDE_ALL_CREDITS"
  }

  amount {
    specified_amount {
      currency_code = "USD"
      units         = tostring(var.monthly_budget_usd)
    }
  }

  threshold_rules {
    threshold_percent = 0.5
  }
  threshold_rules {
    threshold_percent = 0.9
  }
  threshold_rules {
    threshold_percent = 1.0
  }
  threshold_rules {
    threshold_percent = 1.0
    spend_basis       = "FORECASTED_SPEND"
  }

  all_updates_rule {
    monitoring_notification_channels = [google_monitoring_notification_channel.email.id]
    disable_default_iam_recipients   = false
  }
}
