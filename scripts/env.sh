#!/bin/bash
# Shared settings for the helper scripts. Run them from Cloud Shell in the repo root,
# after `terraform apply`. Values come from Terraform outputs, nothing is hard-coded.
# shellcheck disable=SC2034
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tfo() { terraform -chdir="$ROOT/infra" output -raw "$1"; }

PREFIX=ci-daulet-tokhtarov-8413
PROJECT=$(gcloud config get-value project 2>/dev/null)
REGION=europe-west1
LB_IP=$(tfo lb_ip)
APP_URL=$(tfo app_url)
SERVER=$(tfo k3s_server)
SERVER_ZONE=$(tfo k3s_server_zone)
PRIMARY=$PREFIX-mysql-primary
REPLICA=$PREFIX-mysql-replica
BUCKET=$(tfo bucket)
EVIDENCE=$ROOT/evidence
mkdir -p "$EVIDENCE"

zone_of() { gcloud compute instances list --filter="name=$1" --format='value(zone.basename())'; }
ip_of() { gcloud compute instances list --filter="name=$1" --format='value(networkInterfaces[0].networkIP)'; }
# run a command on a VM through IAP (no public IPs anywhere)
on() { local vm=$1; shift; gcloud compute ssh "$vm" --zone "$(zone_of "$vm")" --tunnel-through-iap --quiet --command "$*"; }
kc() { on "$SERVER" "sudo k3s kubectl $*"; }
ts() { date +%H:%M:%S; }
