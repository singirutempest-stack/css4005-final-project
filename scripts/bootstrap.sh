#!/bin/bash
# One-time setup of an empty GCP project, then the first terraform apply.
# Run in Cloud Shell (terraform, gcloud, kubectl and docker are preinstalled):
#   bash scripts/bootstrap.sh <project-id>
set -euo pipefail
PROJECT=${1:?usage: bootstrap.sh <project-id>}
PREFIX=ci-daulet-tokhtarov-8413
REGION=europe-west1
ROOT=$(cd "$(dirname "$0")/.." && pwd)

gcloud config set project "$PROJECT"

echo "== enabling APIs (takes 1-2 min)"
gcloud services enable \
  compute.googleapis.com iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  secretmanager.googleapis.com artifactregistry.googleapis.com monitoring.googleapis.com \
  logging.googleapis.com iap.googleapis.com dns.googleapis.com cloudresourcemanager.googleapis.com \
  billingbudgets.googleapis.com cloudbilling.googleapis.com storage.googleapis.com oslogin.googleapis.com

echo "== Terraform state bucket (private, versioned)"
STATE=gs://$PREFIX-tfstate
if ! gcloud storage buckets describe "$STATE" >/dev/null 2>&1; then
  gcloud storage buckets create "$STATE" --location="$REGION" \
    --uniform-bucket-level-access --public-access-prevention
fi
gcloud storage buckets update "$STATE" --versioning

echo "== billing account for the budget alert"
BILLING=$(gcloud billing projects describe "$PROJECT" --format='value(billingAccountName)' | sed 's|billingAccounts/||')
echo "billing account: $BILLING"

TFVARS=$ROOT/infra/terraform.tfvars
sed -i "s|^project_id .*|project_id         = \"$PROJECT\"|" "$TFVARS"
sed -i "s|^billing_account_id .*|billing_account_id = \"$BILLING\"|" "$TFVARS"
grep -q 'CHANGE-ME' "$TFVARS" && { echo; echo "Fill in alert_email and github_repo in infra/terraform.tfvars, then run:"; \
  echo "  terraform -chdir=infra init -backend-config=bucket=$PREFIX-tfstate && terraform -chdir=infra apply"; exit 0; }

terraform -chdir="$ROOT/infra" init -backend-config="bucket=$PREFIX-tfstate"
time terraform -chdir="$ROOT/infra" apply
