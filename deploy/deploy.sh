#!/bin/bash
# Runs ON the k3s server (as root, via IAP SSH from CI or by hand).
#   deploy.sh deploy <image> <git_sha> <prefix> <bucket>
#   deploy.sh rollback [revision]
#   deploy.sh status
# Builds the Kubernetes Secret from Secret Manager at deploy time, applies the
# manifests, waits for the rollout and undoes it if the new pods never get ready.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)   # repo root: deploy/ and k8s/
K="k3s kubectl"
NS=recipe
GCLOUD=/snap/bin/gcloud

secret() { $GCLOUD secrets versions access latest --secret="$1"; }

deploy() {
  local image=$1 sha=$2 prefix=$3 bucket=$4
  [[ $image == *:* ]] || { echo "image must carry a tag"; exit 2; }

  $K create namespace $NS --dry-run=client -o yaml | $K apply -f - >/dev/null
  /usr/local/bin/ar-pull-secret.sh

  # ---- app secret, built in tmpfs, never on disk ----
  local tmp
  tmp=$(mktemp -d /dev/shm/recipe.XXXXXX)
  ( umask 077
    secret "$prefix-mysql-app-rw"   > "$tmp/DB_PASSWORD"
    secret "$prefix-app-secret-key" > "$tmp/SECRET_KEY"
    printf 'clickhouse://analytics:%s@clickhouse.db.internal:8123/recipes' "$(secret "$prefix-clickhouse-app")" > "$tmp/CLICKHOUSE_URL" )
  $K -n $NS create secret generic recipe-book-secrets \
    --from-file="$tmp/DB_PASSWORD" --from-file="$tmp/SECRET_KEY" --from-file="$tmp/CLICKHOUSE_URL" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  # pods restart when a secret value changes (password rotation without manual steps)
  local secret_hash
  secret_hash=$(cat "$tmp"/* | sha256sum | cut -c1-16)
  rm -rf "$tmp"   # remove now: a failed rollout below exits early

  # ---- app ----
  sed -e "s|__IMAGE__|$image|" -e "s|__GIT_SHA__|$sha|g" -e "s|__BUCKET__|$bucket|" \
    -e "s|__SECRET_HASH__|$secret_hash|" "$HERE/k8s/app/app.yaml" | $K apply -f -

  # ---- monitoring stack ----
  $K apply -f "$HERE/k8s/monitoring/monitoring.yaml" >/dev/null
  $K -n monitoring get secret grafana-admin >/dev/null 2>&1 || \
    $K -n monitoring create secret generic grafana-admin --from-literal=password="$(openssl rand -base64 18 | tr -dc A-Za-z0-9)Gr4f"
  $K -n monitoring create configmap grafana-dashboards \
    --from-file="$HERE/k8s/monitoring/recipe-book-dashboard.json" --dry-run=client -o yaml | $K apply -f - >/dev/null

  # ---- wait; roll back automatically if readiness never passes ----
  if ! $K -n $NS rollout status deployment/recipe-book --timeout=300s; then
    echo "rollout failed, rolling back"
    $K -n $NS rollout undo deployment/recipe-book
    $K -n $NS rollout status deployment/recipe-book --timeout=300s || true
    exit 1
  fi
  status
}

rollback() {
  if [ -n "${1:-}" ]; then
    $K -n $NS rollout undo deployment/recipe-book --to-revision="$1"
  else
    $K -n $NS rollout undo deployment/recipe-book
  fi
  $K -n $NS rollout status deployment/recipe-book --timeout=300s
  status
}

status() {
  $K get nodes -L topology.kubernetes.io/zone
  $K -n $NS get pods -o wide
  $K -n $NS get hpa
  $K -n $NS rollout history deployment/recipe-book
}

cmd=${1:-status}; shift || true
case "$cmd" in
  deploy) deploy "$@" ;;
  rollback) rollback "$@" ;;
  status) status ;;
  *) echo "usage: $0 deploy|rollback|status"; exit 2 ;;
esac
