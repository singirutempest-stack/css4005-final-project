output "lb_ip" {
  value = module.lb.ip
}

output "app_url" {
  value = "https://${module.lb.hostname}"
}

output "registry" {
  value = module.storage.registry_url
}

output "bucket" {
  value = module.storage.bucket
}

output "k3s_server" {
  value = module.cluster.server_name
}

output "k3s_server_zone" {
  value = var.zones[0]
}

output "mysql_primary" {
  value = module.database.primary_name
}

output "mysql_replica" {
  value = module.database.replica_name
}

output "db_hosts" {
  value = module.database.dns_names
}

output "wif_provider" {
  value = module.iam.wif_provider
}

output "ci_service_account" {
  value = module.iam.ci_sa_email
}

# Passwords are never output. Read them from Secret Manager if you really need one:
#   gcloud secrets versions access latest --secret=<prefix>-mysql-admin
output "secret_names" {
  value = module.secrets.names
}
