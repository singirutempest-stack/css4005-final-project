#!/bin/bash
# DB failover drill: stop the primary, promote the replica, repoint the app.
# Measures downtime (RTO target 30 min) and data loss (RPO target 15 min).
#   bash scripts/drill-db-failover.sh
source "$(dirname "$0")/env.sh"
OUT=$EVIDENCE/drill-db-failover-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1

REPLICA_IP=$(ip_of "$REPLICA")
echo "$(ts) replica $REPLICA ip=$REPLICA_IP"

echo "$(ts) writer: one recipe per second through the LB"
WLOG=$(mktemp)
( i=0; while true; do i=$((i+1))
    id=$(curl -sk -m 3 -X POST "https://$LB_IP/api/items" -H 'content-type: application/json' \
      -d "{\"title\":\"drill recipe $i\",\"description\":\"failover drill\"}" | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])' 2>/dev/null || echo FAIL)
    echo "$(date +%s) $i $id" >> "$WLOG"; sleep 1; done ) &
WRITER=$!
trap 'kill $WRITER 2>/dev/null || true' EXIT
sleep 15

echo "$(ts) replication status before:"
on "$REPLICA" "sudo mysql -e 'SHOW REPLICA STATUS\G' | grep -E 'Running|Seconds_Behind|Executed_Gtid'"

T0=$(date +%s)
echo "$(ts) == T0: stopping primary $PRIMARY (simulated failure)"
gcloud compute instances stop "$PRIMARY" --zone "$(zone_of "$PRIMARY")" --quiet --async
LAST_OK_BEFORE=$(grep -v FAIL "$WLOG" | tail -1 | awk '{print $3}')

echo "$(ts) promote replica"
on "$REPLICA" "sudo mysql -e 'STOP REPLICA; RESET REPLICA ALL; SET PERSIST super_read_only = OFF; SET PERSIST read_only = OFF;'"

echo "$(ts) repoint mysql.db.internal -> $REPLICA_IP"
gcloud dns record-sets update mysql.db.internal. --zone="$PREFIX-db" --type=A --ttl=30 --rrdatas="$REPLICA_IP"

echo "$(ts) restart app pods so connection pools pick up the new address"
kc -n recipe rollout restart deployment/recipe-book
kc -n recipe rollout status deployment/recipe-book --timeout=300s

echo "$(ts) wait until writes succeed again"
until curl -sk -m 3 -X POST "https://$LB_IP/api/items" -H 'content-type: application/json' -d '{"title":"post-failover check"}' | grep -q '"id"'; do sleep 2; done
T1=$(date +%s)
sleep 5; kill $WRITER 2>/dev/null || true

echo
echo "== RESULT"
echo "downtime (T0 -> first successful write): $((T1 - T0)) s  (RTO target 1800 s)"
FAILED=$(grep -c FAIL "$WLOG" || true)
echo "writer: $(wc -l < "$WLOG") attempts, $FAILED failed"
echo "last id acknowledged before failure: $LAST_OK_BEFORE"
on "$REPLICA" "sudo mysql -N -e 'SELECT id FROM recipes.items'" | tr -d '\r' | sort > "$WLOG.db"
echo "max id now on the new primary: $(sort -n "$WLOG.db" | tail -1)"
grep -v FAIL "$WLOG" | awk '{print $3}' | sort > "$WLOG.acked"
# comm needs plain lexical order, not sort -n
LOST=$(comm -23 "$WLOG.acked" "$WLOG.db" | wc -l)
echo "acknowledged writes missing after failover: $LOST (RPO target 15 min)"
echo "log: $OUT"
echo
echo "To rebuild protection later: see README 'After the failover drill'."
