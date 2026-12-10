#!/bin/bash
# Restore test: newest logical backup from the bucket -> a fresh database
# (recipes_restore) on the replica VM, timed against RTO 30 min.
#   bash scripts/drill-restore.sh [vm]     default vm: the replica
source "$(dirname "$0")/env.sh"
VM=${1:-$REPLICA}
OUT=$EVIDENCE/drill-restore-$(date +%Y%m%d-%H%M%S).log
exec > >(tee "$OUT") 2>&1

echo "$(ts) backups in the bucket (newest last):"
gcloud storage ls -l "gs://$BUCKET/backups/mysql/full/" | sort -k2 | tail -5
LATEST=$(gcloud storage ls "gs://$BUCKET/backups/mysql/full/" | sort | tail -1)
[ -n "$LATEST" ] || { echo "no backup yet: run 'sudo systemctl start mysql-backup-full' on the primary"; exit 1; }
echo "$(ts) restoring $LATEST into recipes_restore on $VM"

# The replica is read-only and has no rights on backups/: the dump is streamed in
# from Cloud Shell (your credentials), the database lives only for this test.
T0=$(date +%s)
# shellcheck disable=SC2016 # backticks are SQL quoting, not shell
gcloud storage cat "$LATEST" | gunzip | sed -e 's/`recipes`/`recipes_restore`/g' \
  | gcloud compute ssh "$VM" --zone "$(zone_of "$VM")" --tunnel-through-iap --quiet --command \
    "sudo mysql -e 'SET GLOBAL super_read_only=0; SET GLOBAL read_only=0; DROP DATABASE IF EXISTS recipes_restore;' && sudo mysql --init-command='SET sql_log_bin=0'"
T1=$(date +%s)

on "$VM" "sudo mysql -N -e \"SELECT 'rows restored', COUNT(*) FROM recipes_restore.items; SELECT 'rows live', COUNT(*) FROM recipes.items;\""
on "$VM" "sudo mysql -e 'SET sql_log_bin=0; DROP DATABASE recipes_restore;' && if [ \$(sudo mysql -N -e 'SELECT COUNT(*) FROM performance_schema.replication_connection_configuration') -gt 0 ]; then sudo mysql -e 'SET GLOBAL super_read_only=1'; fi"

echo
echo "== RESULT: restore took $((T1 - T0)) s (RTO target 1800 s), backup age:"
gcloud storage ls -l "$LATEST" | head -1
echo "log: $OUT"
