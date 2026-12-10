#!/bin/bash
# Least privilege check: app_rw cannot DROP, app_ro cannot INSERT.
# The users only exist for the app subnet, so the client runs as a short-lived pod in k3s.
#   bash scripts/test-db-roles.sh
source "$(dirname "$0")/env.sh"
OUT=$EVIDENCE/db-denied.txt
exec > >(tee "$OUT") 2>&1
set +e

echo "$(ts) server version on the primary:"
on "$PRIMARY" "mysql --version; sudo mysql -N -e 'SELECT VERSION()'"

try() { # try <user> <secret> <sql>
  local pw
  pw=$(gcloud secrets versions access latest --secret="$PREFIX-$2")
  echo
  echo "$(ts) as $1: $3"
  local n=sqlcheck-$RANDOM k="sudo k3s kubectl -n default"
  # no attach: the client exits before kubectl can attach, so wait for the pod and read its log
  on "$SERVER" "$k run $n --restart=Never --image=mysql:8.0 --env=MYSQL_PWD=$pw --command -- mysql -h mysql.db.internal -u $1 -e \"$3\" >/dev/null; for i in \$(seq 60); do case \$($k get pod $n -o jsonpath={.status.phase}) in Succeeded|Failed) break;; esac; sleep 2; done; $k logs $n; $k delete pod $n --wait=false >/dev/null" 2>/dev/null
}

try app_rw mysql-app-rw 'SELECT COUNT(*) AS items FROM recipes.items'
try app_rw mysql-app-rw 'DROP TABLE recipes.items'
try app_ro mysql-app-ro 'SELECT COUNT(*) AS items FROM recipes.items'
try app_ro mysql-app-ro "INSERT INTO recipes.items(title) VALUES ('x')"
echo
echo "log: $OUT"
