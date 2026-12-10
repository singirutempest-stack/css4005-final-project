variable "prefix" { type = string }
variable "password_min_length" { type = number }

# Generated passwords meet the variant policy: length >= 14, upper, lower, digit.
# Symbols are not required by the variant, and leaving them out avoids URL and
# shell escaping problems in DB_URL and startup scripts. Length 24 > 14.
locals {
  db_passwords = ["mysql-admin", "mysql-app-rw", "mysql-app-ro", "mysql-repl", "mysql-monitor", "clickhouse-app", "clickhouse-admin"]
  pw_length    = max(24, var.password_min_length)
}

resource "random_password" "db" {
  for_each    = toset(local.db_passwords)
  length      = local.pw_length
  special     = false
  min_upper   = 2
  min_lower   = 2
  min_numeric = 2
}

resource "random_password" "secret_key" {
  length  = 48
  special = false
}

resource "random_password" "k3s_token" {
  length  = 48
  special = false
}

locals {
  values = merge(
    { for k, v in random_password.db : k => v.result },
    {
      "app-secret-key" = random_password.secret_key.result
      "k3s-token"      = random_password.k3s_token.result
    }
  )
}

resource "google_secret_manager_secret" "this" {
  for_each  = toset(concat(local.db_passwords, ["app-secret-key", "k3s-token"]))
  secret_id = "${var.prefix}-${each.key}"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "this" {
  for_each    = google_secret_manager_secret.this
  secret      = each.value.id
  secret_data = local.values[each.key]
}

output "names" {
  value = {
    mysql_admin      = google_secret_manager_secret.this["mysql-admin"].secret_id
    mysql_app_rw     = google_secret_manager_secret.this["mysql-app-rw"].secret_id
    mysql_app_ro     = google_secret_manager_secret.this["mysql-app-ro"].secret_id
    mysql_repl       = google_secret_manager_secret.this["mysql-repl"].secret_id
    mysql_monitor    = google_secret_manager_secret.this["mysql-monitor"].secret_id
    clickhouse_app   = google_secret_manager_secret.this["clickhouse-app"].secret_id
    clickhouse_admin = google_secret_manager_secret.this["clickhouse-admin"].secret_id
    app_secret_key   = google_secret_manager_secret.this["app-secret-key"].secret_id
    k3s_token        = google_secret_manager_secret.this["k3s-token"].secret_id
  }
}

# Maps keyed by static names, so for_each keys are known at plan time.
# k3s nodes: join token + what the app pods need. Nothing else.
output "node_secret_ids" {
  value = { for k in ["k3s-token", "mysql-app-rw", "clickhouse-app", "app-secret-key"] : k => google_secret_manager_secret.this[k].id }
}

# DB VMs: database credentials only.
output "db_secret_ids" {
  value = { for k in ["mysql-admin", "mysql-app-rw", "mysql-app-ro", "mysql-repl", "mysql-monitor", "clickhouse-app", "clickhouse-admin"] : k => google_secret_manager_secret.this[k].id }
}
