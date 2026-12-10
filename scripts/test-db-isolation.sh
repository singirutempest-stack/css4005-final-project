#!/bin/bash
# Proves the DB port is reachable only from the app tier:
#  1. from the internet (Cloud Shell)       -> must fail
#  2. from a throwaway VM in the public tier -> must fail
#  3. from the k3s server (app tier)         -> must succeed
source "$(dirname "$0")/env.sh"
OUT=$EVIDENCE/db-isolation-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1
DB_IP=$(ip_of "$PRIMARY")
echo "MySQL primary private IP: $DB_IP (no public IP exists)"
gcloud compute instances describe "$PRIMARY" --zone "$(zone_of "$PRIMARY")" --format='value(networkInterfaces[0].accessConfigs)' | sed 's/^$/accessConfigs: none (no external IP)/'

echo; echo "== 1. internet -> $DB_IP:3306"
timeout 5 bash -c "echo > /dev/tcp/$DB_IP/3306" 2>&1 && echo "OPEN (bad)" || echo "unreachable (expected)"

echo; echo "== 2. public tier -> $DB_IP:3306"
gcloud compute instances create "$PREFIX-probe" --zone "$REGION-b" --machine-type e2-micro \
  --subnet "$PREFIX-public" --no-address --image-family debian-12 --image-project debian-cloud \
  --labels project="$PREFIX" --shielded-secure-boot --quiet >/dev/null
sleep 40
on "$PREFIX-probe" "timeout 5 bash -c 'echo > /dev/tcp/$DB_IP/3306' && echo 'OPEN (bad)' || echo 'blocked (expected)'" || true
gcloud compute instances delete "$PREFIX-probe" --zone "$REGION-b" --quiet --async

echo; echo "== 3. app tier (k3s server) -> $DB_IP:3306"
on "$SERVER" "timeout 5 bash -c 'echo > /dev/tcp/$DB_IP/3306' && echo 'open (expected)' || echo 'blocked (bad)'"

echo; echo "== firewall rules and policy"
gcloud compute firewall-rules list --filter="network~$PREFIX-vpc" \
  --format='table(name,direction,priority,sourceRanges.list(),sourceServiceAccounts.list(),targetServiceAccounts.list(),allowed[].map().firewall_rule().list(),denied[].map().firewall_rule().list())'
gcloud compute network-firewall-policies rules list --firewall-policy "$PREFIX-db-guard" --global-firewall-policy 2>/dev/null \
  || gcloud compute network-firewall-policies describe "$PREFIX-db-guard" --global
echo "log: $OUT"
