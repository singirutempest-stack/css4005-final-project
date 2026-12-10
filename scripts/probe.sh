#!/bin/bash
# User-visible impact meter: hits the LB every 0.5 s and logs status codes.
#   bash scripts/probe.sh [seconds] [path]      (Ctrl+C to stop early)
# Prints a summary: total, non-200 count, longest outage.
source "$(dirname "$0")/env.sh"
DURATION=${1:-600}
URL_PATH=${2:-/readyz}
LOG=$EVIDENCE/probe-$(date +%Y%m%d-%H%M%S).log
end=$((SECONDS + DURATION)); ok=0; bad=0; down_since=""; longest=0
summary() {
  echo "total=$((ok + bad)) ok=$ok failed=$bad longest_outage=${longest}s log=$LOG" | tee -a "$LOG"
}
trap 'summary; exit 0' INT
while [ $SECONDS -lt $end ]; do
  code=$(curl -sk -o /dev/null -m 3 -w '%{http_code}' "https://$LB_IP$URL_PATH" || echo 000)
  echo "$(date +%H:%M:%S.%N | cut -c1-12) $code" >> "$LOG"
  if [ "$code" = 200 ]; then
    ok=$((ok + 1))
    if [ -n "$down_since" ]; then d=$((SECONDS - down_since)); [ $d -gt $longest ] && longest=$d; down_since=""; fi
  else
    bad=$((bad + 1)); [ -z "$down_since" ] && down_since=$SECONDS
  fi
  sleep 0.5
done
summary
