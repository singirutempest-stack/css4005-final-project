#!/bin/bash
# Zone-failure drill: remove every k3s agent in one zone. Pods must move to the other
# zone, the LB must keep serving, the MIG/autoscaler must rebuild capacity.
#   bash scripts/drill-zone.sh [zone]      default: europe-west1-b
# Run scripts/probe.sh in a second Cloud Shell tab to measure user-visible impact.
source "$(dirname "$0")/env.sh"
ZONE=${1:-europe-west1-b}
OUT=$EVIDENCE/drill-zone-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1

echo "$(ts) before:"
kc get nodes -L topology.kubernetes.io/zone
kc -n recipe get pods -o wide

NODES=$(kc get nodes -l topology.kubernetes.io/zone="$ZONE" --no-headers -o custom-columns=N:.metadata.name | tr -d '\r' | grep agent || true)
[ -n "$NODES" ] || { echo "no agents in $ZONE"; exit 1; }
echo "$(ts) agents in $ZONE: $NODES"

echo "$(ts) cordon + drain (like a zone going away gracefully)"
for n in $NODES; do kc drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=120s --force || true; done
kc -n recipe get pods -o wide

echo "$(ts) delete the VMs of $ZONE from the MIG"
gcloud compute instance-groups managed delete-instances "$PREFIX-agents" --region "$REGION" \
  --instances="$(echo "$NODES" | tr '\n' ',' | sed 's/,$//')" --quiet

for _ in $(seq 1 30); do
  echo "--- $(ts)"
  kc -n recipe get pods -o wide --no-headers
  gcloud compute instance-groups managed list-instances "$PREFIX-agents" --region "$REGION" \
    --format='table(name,zone.basename(),status,currentAction)'
  sleep 30
done

echo "$(ts) after:"
kc get nodes -L topology.kubernetes.io/zone
kc -n recipe get pods -o wide
echo "log: $OUT"
