# Personal variant, CSS4005 final project. No secrets in this file.
prefix                  = "ci-daulet-tokhtarov-8413"
vpc_cidr                = "10.158.0.0/16"
app_name                = "recipe-book"
app_owner               = "Tokhtarov Daulet"
traffic_pattern         = "spiky"
rpo_minutes             = 15
rto_minutes             = 30
monthly_budget_usd      = 40
hpa_cpu_target          = 60
password_min_length     = 14
password_require_symbol = false
alert_cpu_pct           = 80
alert_5xx_per_min       = 10
backup_retention_days   = 30
clickhouse_required     = true
# cluster type: k3s-on-autoscaled-vms (see modules/cluster)
# database engine: mysql, self-hosted (see modules/database)

# Environment. Fill these in before the first apply.
project_id         = "project-d5a05d9a-2686-4d39-84a"
region             = "europe-west1"
zones              = ["europe-west1-b", "europe-west1-c"]
billing_account_id = "013888-7DE146-FC7908"
alert_email        = "singirutempest@gmail.com"
github_repo        = "singirutempest-stack/css4005-final-project"
