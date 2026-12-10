# ---- personal variant (values live in terraform.tfvars) ----
variable "prefix" {
  description = "Resource name prefix from the variant; also the 'project' label on everything."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR from the variant."
  type        = string
}

variable "app_name" {
  description = "APP_NAME shown by the app (variant theme)."
  type        = string
}

variable "app_owner" {
  type = string
}

variable "traffic_pattern" {
  description = "steady | spiky | scheduled-peaks. Drives the node autoscaling policy."
  type        = string
}

variable "rpo_minutes" {
  type = number
}

variable "rto_minutes" {
  type = number
}

variable "monthly_budget_usd" {
  type = number
}

variable "hpa_cpu_target" {
  type = number
}

variable "password_min_length" {
  type = number
}

variable "password_require_symbol" {
  type = bool
}

variable "alert_cpu_pct" {
  type = number
}

variable "alert_5xx_per_min" {
  type = number
}

variable "backup_retention_days" {
  type = number
}

variable "clickhouse_required" {
  type = bool
}

# ---- environment ----
variable "project_id" {
  type = string
}

variable "region" {
  type    = string
  default = "europe-west1"
}

variable "zones" {
  description = "Two zones in the region. Index 0 hosts the k3s server, MySQL primary and ClickHouse."
  type        = list(string)
  default     = ["europe-west1-b", "europe-west1-c"]
}

variable "billing_account_id" {
  description = "Billing account for the budget alert (gcloud billing accounts list). Empty = skip budget."
  type        = string
  default     = ""
}

variable "alert_email" {
  description = "Where alerts and budget notifications go."
  type        = string
}

variable "github_repo" {
  description = "owner/repo allowed to deploy through Workload Identity Federation."
  type        = string
}

# ---- sizing (kept under the 12 vCPU default quota of a trial project) ----
variable "server_machine_type" {
  type    = string
  default = "e2-small"
}

variable "agent_machine_type" {
  description = "n1-standard-1 counts as 1 vCPU against quota and has 3.75 GB RAM."
  type        = string
  default     = "n1-standard-1"
}

variable "agent_spot" {
  description = "Run k3s agents as Spot VMs (stateless, about 70% cheaper)."
  type        = bool
  default     = true
}

variable "agent_min" {
  type    = number
  default = 2
}

variable "agent_max" {
  type    = number
  default = 3
}

variable "db_machine_type" {
  type    = string
  default = "e2-small"
}

variable "clickhouse_machine_type" {
  type    = string
  default = "e2-small"
}

variable "replica_lag_alert" {
  description = "Create the MySQL replica lag alert. Set true after the first apply, once the Ops Agent metric exists."
  type        = bool
  default     = false
}
