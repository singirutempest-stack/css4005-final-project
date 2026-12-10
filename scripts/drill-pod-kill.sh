#!/bin/bash
# Self-healing check: delete one app pod while the probe hits the LB, time the replacement.
#   bash scripts/drill-pod-kill.sh
source "$(dirname "$0")/env.sh"
OUT=$EVIDENCE/drill-pod-kill-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1
set +e

bash "$ROOT/scripts/probe.sh" 150 > /dev/null &
PROBE=$!
sleep 15

echo "$(ts) before:"
kc -n recipe get pods -o wide
POD=$(kc -n recipe get pods -l app=recipe-book --no-headers -o custom-columns=N:.metadata.name | tr -d '\r' | head -1)
echo "$(ts) deleting $POD"
T0=$(date +%s)
kc -n recipe delete pod "$POD" --wait=false
WANT=$(kc -n recipe get deploy recipe-book -o jsonpath='{.spec.replicas}' | tr -d '\r')
for _ in $(seq 1 60); do
  READY=$(kc -n recipe get deploy recipe-book -o jsonpath='{.status.readyReplicas}' | tr -d '\r')
  NEWEST=$(kc -n recipe get pods -l app=recipe-book --sort-by=.metadata.creationTimestamp --no-headers | tail -1 | tr -d '\r')
  case "$NEWEST" in *"1/1"*Running*) [ "$READY" = "$WANT" ] && break ;; esac
  sleep 2
done
T1=$(date +%s)
echo "$(ts) replacement ready after about $((T1 - T0)) s (includes ~4 s of IAP ssh per check)"
kc -n recipe get pods -o wide
wait $PROBE
echo "probe: $(tail -1 "$(find "$EVIDENCE" -name 'probe-*.log' -newer "$OUT" | sort | tail -1)")"
echo "log: $OUT"
