#!/bin/bash
# After drill-db-failover.sh: bring the old primary back as a replica, then do a planned
# switchover so the roles match Terraform again (primary VM writable, replica VM read-only).
#   bash scripts/db-switchback.sh
source "$(dirname "$0")/env.sh"
OUT=$EVIDENCE/db-switchback-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1
P_IP=$(ip_of "$PRIMARY"); R_IP=$(ip_of "$REPLICA")
sq() { local vm=$1; shift; on "$vm" "sudo mysql -N -e \"$*\"" 2>/dev/null | tr -d '\r'; }
gtid() { sq "$1" 'SELECT @@global.gtid_executed' | sed 's/\\n//g' | tr -d '\n '; } # mysql -N prints newlines as a literal \n
SRC="SOURCE_USER='repl', SOURCE_PASSWORD='\$(sudo cat /etc/mysql/platform-secrets/repl)', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1, SOURCE_CONNECT_RETRY=10"

echo "$(ts) 1. start the old primary and make it read-only"
gcloud compute instances start "$PRIMARY" --zone "$(zone_of "$PRIMARY")" --quiet
until sq "$PRIMARY" 'SELECT 1' | grep -q 1; do sleep 10; done
sleep 60 # startup script restarts mysqld once
until sq "$PRIMARY" 'SELECT 1' | grep -q 1; do sleep 10; done
sq "$PRIMARY" 'SET PERSIST super_read_only = ON'

echo "$(ts) 2. errant transaction check (old primary must be a subset of the new one)"
OLD=$(gtid "$PRIMARY"); NEW=$(gtid "$REPLICA")
echo "old primary: $OLD"; echo "new primary: $NEW"
SUB=$(sq "$REPLICA" "SELECT GTID_SUBSET('$OLD', '$NEW')")
if [ "$SUB" != 1 ]; then
  echo "old primary has transactions the new one never got (writes acknowledged after the promotion):"
  sq "$REPLICA" "SELECT GTID_SUBTRACT('$OLD', '$NEW')"
  echo "rows on the old primary that are missing on the new one:"
  sq "$PRIMARY" "SELECT id, title, created_at FROM recipes.items WHERE description='failover drill' ORDER BY id" > "$OUT.old-rows"
  sq "$REPLICA" "SELECT id, title, created_at FROM recipes.items WHERE description='failover drill' ORDER BY id" > "$OUT.new-rows"
  grep -vxF -f "$OUT.new-rows" "$OUT.old-rows" || true
  rm -f "$OUT.old-rows" "$OUT.new-rows"
  echo "$(ts) reseed the old primary from the new one (drop recipes, reset GTIDs, load a consistent dump)"
  sq "$PRIMARY" 'SET GLOBAL super_read_only = OFF; SET sql_log_bin = 0; DROP DATABASE recipes; RESET MASTER; SET GLOBAL super_read_only = ON'
  on "$REPLICA" "sudo mysqldump --single-transaction --set-gtid-purged=ON --databases recipes" 2>/dev/null \
    | on "$PRIMARY" "sudo mysql --init-command='SET GLOBAL super_read_only = OFF'; sudo mysql -e 'SET GLOBAL super_read_only = ON'" 2>/dev/null
  echo "old primary GTIDs now: $(gtid "$PRIMARY")"
fi

echo "$(ts) 3. old primary replicates from the new one"
on "$PRIMARY" "sudo mysql -e \"CHANGE REPLICATION SOURCE TO SOURCE_HOST='$R_IP', $SRC; START REPLICA;\"" 2>/dev/null
sleep 15
on "$PRIMARY" "sudo mysql -e 'SHOW REPLICA STATUS\G' | grep -E 'Running:|Seconds_Behind'" 2>/dev/null

echo "$(ts) 4. planned switchover back: freeze writes on the replica VM"
T0=$(date +%s)
sq "$REPLICA" 'SET GLOBAL super_read_only = ON'
NEW=$(gtid "$REPLICA")
until [ "$(sq "$PRIMARY" "SELECT GTID_SUBSET('$NEW', @@global.gtid_executed)")" = 1 ]; do sleep 2; done
echo "$(ts) primary VM caught up, promote it"
sq "$PRIMARY" 'STOP REPLICA; RESET REPLICA ALL; SET PERSIST super_read_only = OFF; SET PERSIST read_only = OFF'
gcloud dns record-sets update mysql.db.internal. --zone="$PREFIX-db" --type=A --ttl=30 --rrdatas="$P_IP"
kc -n recipe rollout restart deployment/recipe-book
kc -n recipe rollout status deployment/recipe-book --timeout=300s
until curl -sk -m 3 -X POST "https://$LB_IP/api/items" -H 'content-type: application/json' -d '{"title":"switchback check"}' | grep -q '"id"'; do sleep 2; done
T1=$(date +%s)
echo "$(ts) writes back on the primary VM after $((T1 - T0)) s"

echo "$(ts) 5. replica VM follows the primary again"
sq "$REPLICA" 'SET PERSIST read_only = ON; SET PERSIST super_read_only = ON'
on "$REPLICA" "sudo mysql -e \"CHANGE REPLICATION SOURCE TO SOURCE_HOST='$P_IP', $SRC; START REPLICA;\"" 2>/dev/null
sleep 10
on "$REPLICA" "sudo mysql -e 'SHOW REPLICA STATUS\G' | grep -E 'Source_Host|Running:|Seconds_Behind|Auto_Position'" 2>/dev/null
echo "log: $OUT"
