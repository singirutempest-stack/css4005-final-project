locals {
  # Three regional subnets carved out of the variant CIDR (GCP subnets are regional,
  # each spans both zones). /20 each, the rest of the /16 is free for growth.
  subnets = {
    public = cidrsubnet(var.vpc_cidr, 4, 0) # 10.158.0.0/20  reserved for LB-facing / proxy resources
    app    = cidrsubnet(var.vpc_cidr, 4, 1) # 10.158.16.0/20 k3s server + agents
    db     = cidrsubnet(var.vpc_cidr, 4, 2) # 10.158.32.0/20 MySQL primary, replica, ClickHouse
  }
  db_dns_zone = "db.internal."
}

module "network" {
  source  = "./modules/network"
  prefix  = var.prefix
  region  = var.region
  subnets = local.subnets

  node_sa = module.iam.node_sa_email
  db_sa   = module.iam.db_sa_email
}

module "storage" {
  source                = "./modules/storage"
  prefix                = var.prefix
  region                = var.region
  backup_retention_days = var.backup_retention_days
}

module "secrets" {
  source              = "./modules/secrets"
  prefix              = var.prefix
  password_min_length = var.password_min_length
}

module "iam" {
  source      = "./modules/iam"
  prefix      = var.prefix
  project_id  = var.project_id
  github_repo = var.github_repo
  bucket      = module.storage.bucket
  registry_id = module.storage.registry_id
  region      = var.region

  node_secret_ids = module.secrets.node_secret_ids
  db_secret_ids   = module.secrets.db_secret_ids
}

module "database" {
  source     = "./modules/database"
  prefix     = var.prefix
  project_id = var.project_id
  region     = var.region
  zones      = var.zones
  subnet     = module.network.subnet_ids["db"]
  network_id = module.network.network_id
  db_sa      = module.iam.db_sa_email

  machine_type            = var.db_machine_type
  clickhouse_machine_type = var.clickhouse_machine_type
  clickhouse_required     = var.clickhouse_required
  bucket                  = module.storage.bucket
  secret_names            = module.secrets.names
  password_min_length     = var.password_min_length
  password_require_symbol = var.password_require_symbol
  backup_retention_days   = var.backup_retention_days
  dns_zone                = local.db_dns_zone
  app_subnet_cidr         = local.subnets["app"]
  db_subnet_cidr          = local.subnets["db"]

  depends_on = [module.network]
}

module "cluster" {
  source     = "./modules/cluster"
  prefix     = var.prefix
  project_id = var.project_id
  region     = var.region
  zones      = var.zones
  subnet     = module.network.subnet_ids["app"]
  node_sa    = module.iam.node_sa_email

  server_machine_type = var.server_machine_type
  agent_machine_type  = var.agent_machine_type
  agent_spot          = var.agent_spot
  agent_min           = var.agent_min
  agent_max           = var.agent_max
  traffic_pattern     = var.traffic_pattern
  k3s_token_secret    = module.secrets.names["k3s_token"]
  registry_host       = "${var.region}-docker.pkg.dev"

  depends_on = [module.network]
}

module "lb" {
  source         = "./modules/lb"
  prefix         = var.prefix
  instance_group = module.cluster.instance_group
}

module "monitoring" {
  source             = "./modules/monitoring"
  prefix             = var.prefix
  project_id         = var.project_id
  alert_email        = var.alert_email
  alert_cpu_pct      = var.alert_cpu_pct
  alert_5xx_per_min  = var.alert_5xx_per_min
  lb_ip              = module.lb.ip
  url_map_name       = module.lb.url_map_name
  mig_name           = module.cluster.mig_name
  billing_account_id = var.billing_account_id
  monthly_budget_usd = var.monthly_budget_usd
  replica_lag_alert  = var.replica_lag_alert
}
