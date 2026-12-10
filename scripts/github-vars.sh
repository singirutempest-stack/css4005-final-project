#!/bin/bash
# Prints the GitHub repository Variables the workflows need (Settings > Secrets and
# variables > Actions > Variables). None of them is secret. With gh CLI logged in,
# pass --apply to set them directly.
source "$(dirname "$0")/env.sh"
declare -A V=(
  [GCP_PROJECT]=$PROJECT
  [GCP_REGION]=$REGION
  [PREFIX]=$PREFIX
  [GCP_WIF_PROVIDER]=$(tfo wif_provider)
  [GCP_CI_SA]=$(tfo ci_service_account)
  [K3S_SERVER]=$SERVER
  [K3S_ZONE]=$SERVER_ZONE
  [BUCKET]=$BUCKET
  [LB_IP]=$LB_IP
)
for k in "${!V[@]}"; do
  if [ "${1:-}" = --apply ]; then gh variable set "$k" --body "${V[$k]}"; else printf '%-18s %s\n' "$k" "${V[$k]}"; fi
done
