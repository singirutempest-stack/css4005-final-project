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
# The probe has no SSH access (IAP SSH is allowed only for our own service accounts),
# so it tests the port in its startup script and prints the result to the serial console.
gcloud compute instances create "$PREFIX-probe" --zone "$REGION-b" --machine-type e2-micro \
  --subnet "$PREFIX-public" --no-address --image-family debian-12 --image-project debian-cloud \
  --labels project="$PREFIX" --shielded-secure-boot --quiet \
  --metadata startup-script="timeout 5 bash -c 'echo > /dev/tcp/$DB_IP/3306' && echo 'PROBE: OPEN (bad)' > /dev/ttyS0 || echo 'PROBE: blocked (expected)' > /dev/ttyS0" >/dev/null
for _ in $(seq 1 30); do
  R=$(gcloud compute instances get-serial-port-output "$PREFIX-probe" --zone "$REGION-b" 2>/dev/null | grep -m1 -o 'PROBE: .*' || true)
  [ -n "$R" ] && break; sleep 5
done
echo "${R:-PROBE: no result}"
gcloud compute instances delete "$PREFIX-probe" --zone "$REGION-b" --quiet >/dev/null 2>&1 &

echo; echo "== 3. app tier (k3s server) -> $DB_IP:3306"
on "$SERVER" "timeout 5 bash -c 'echo > /dev/tcp/$DB_IP/3306' && echo 'open (expected)' || echo 'blocked (bad)'"

echo; echo "== firewall rules and policy"
gcloud compute firewall-rules list --filter="network~$PREFIX-vpc" \
  --format='table(name,direction,priority,sourceRanges.list(),sourceServiceAccounts.list(),targetServiceAccounts.list(),allowed[].map().firewall_rule().list(),denied[].map().firewall_rule().list())'
gcloud compute network-firewall-policies rules list --firewall-policy "$PREFIX-db-guard" --global-firewall-policy 2>/dev/null \
  || gcloud compute network-firewall-policies describe "$PREFIX-db-guard" --global
echo "log: $OUT"
