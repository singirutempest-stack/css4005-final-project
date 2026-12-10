terraform {
  required_version = ">= 1.6"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.20"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # State lives in a private, versioned GCS bucket created by scripts/bootstrap.sh.
  # GCS backend locks state natively. The bucket name is passed at init time:
  #   terraform init -backend-config="bucket=<prefix>-tfstate"
  backend "gcs" {
    prefix = "platform"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  # budgets API needs a quota project when run with user credentials (Cloud Shell)
  billing_project       = var.project_id
  user_project_override = true

  default_labels = {
    project = var.prefix
    owner   = "daulet-tokhtarov"
    managed = "terraform"
  }
}
