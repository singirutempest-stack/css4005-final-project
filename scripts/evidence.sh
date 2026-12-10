#!/bin/bash
# Collects the text evidence the report asks for into evidence/<name>.txt.
#   bash scripts/evidence.sh
source "$(dirname "$0")/env.sh"
cd "$EVIDENCE"
save() { local f=$1; shift; echo "== $*" > "$f.txt"; ( "$@" ) >> "$f.txt" 2>&1 || true; echo "saved $f.txt"; }

save k8s-nodes        kc get nodes -L topology.kubernetes.io/zone -o wide
save k8s-pods         kc -n recipe get pods -o wide
save k8s-hpa          kc -n recipe get hpa
save k8s-rollout      kc -n recipe rollout history deployment/recipe-book
save k8s-all          kc -n recipe get deploy,rs,svc,ingress,pdb,configmap,secret
save server-systemctl on "$SERVER" "sudo systemctl status k3s --no-pager | head -15; sudo ss -tulpn"
save db-systemctl     on "$PRIMARY" "sudo systemctl status mysql --no-pager | head -15; sudo ss -tulpn; df -h /var/lib/mysql; systemctl list-timers 'mysql-backup*' --no-pager"
save db-replication   on "$REPLICA" "sudo mysql -e 'SHOW REPLICA STATUS\G'"
save db-roles         on "$PRIMARY" "sudo mysql -e \"SELECT user,host FROM mysql.user; SHOW GRANTS FOR 'app_rw'@'10.158.16.0/255.255.240.0'; SHOW GRANTS FOR 'app_ro'@'10.158.16.0/255.255.240.0'; SHOW VARIABLES LIKE 'validate_password%';\""
save db-weak-password on "$PRIMARY" "sudo mysql -e \"CREATE USER 'weak'@'localhost' IDENTIFIED BY 'recipes2026';\"; sudo mysql -e \"CREATE USER 'weak2'@'localhost' IDENTIFIED BY 'Short1a';\""
save clickhouse       on "$PREFIX-clickhouse" "sudo systemctl status clickhouse-server --no-pager | head -10; clickhouse-client -q 'SELECT action, count() FROM recipes.events GROUP BY action'"
save bucket           gcloud storage buckets describe "gs://$BUCKET" --format=yaml
save bucket-backups   gcloud storage ls -l -r "gs://$BUCKET/backups/"
save snapshots        gcloud compute snapshots list --filter="labels.project=$PREFIX" --format='table(name,sourceDisk.basename(),creationTimestamp,diskSizeGb,storageBytes)'
save disks            gcloud compute disks list --filter="labels.project=$PREFIX" --format='table(name,zone.basename(),type.basename(),sizeGb,diskEncryptionKey.kmsKeyName.yesno(yes=CMEK,no=Google-managed),resourcePolicies.basename())'
save instances        gcloud compute instances list --filter="labels.project=$PREFIX" --format='table(name,zone.basename(),machineType.basename(),networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs[0].natIP,scheduling.provisioningModel,status)'
save subnets          gcloud compute networks subnets list --filter="network~$PREFIX-vpc" --format='table(name,region.basename(),ipCidrRange,privateIpGoogleAccess)'
save routes           gcloud compute routes list --filter="network~$PREFIX-vpc"
save nat              gcloud compute routers nats describe "$PREFIX-nat" --router "$PREFIX-router" --region "$REGION"
save iam-sa           gcloud iam service-accounts list --filter="email~$PREFIX"
save iam-policy       gcloud projects get-iam-policy "$PROJECT" --flatten='bindings[].members' --filter="bindings.members~$PREFIX" --format='table(bindings.role,bindings.members)'
save secrets          gcloud secrets list --filter="name~$PREFIX" --format='table(name,createTime,replication.automatic.yesno(yes=auto))'
save mig              gcloud compute instance-groups managed describe "$PREFIX-agents" --region "$REGION"
save autoscaler       gcloud compute instance-groups managed describe "$PREFIX-agents" --region "$REGION" --format='yaml(status.autoscaler)'
save lb-health        gcloud compute backend-services get-health "$PREFIX-app" --global
save certs            gcloud compute ssl-certificates list --filter="name~$PREFIX"
save registry         gcloud artifacts docker images list "$REGION-docker.pkg.dev/$PROJECT/$PREFIX/recipe-book" --include-tags
save alerts           gcloud alpha monitoring policies list --filter="displayName~$PREFIX" --format='table(displayName,enabled)'
save app-info         curl -sk "https://$LB_IP/info"
save signed-url       bash -c "id=\$(curl -sk -X POST https://$LB_IP/api/items -H 'content-type: application/json' -d '{\"title\":\"Plov\",\"description\":\"rice, carrots, lamb\"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)[\"id\"])'); echo 'recipe card' > /tmp/plov.txt; curl -sk -F file=@/tmp/plov.txt https://$LB_IP/api/items/\$id/attachment; echo; u=\$(curl -sk https://$LB_IP/api/items/\$id/attachment/url | python3 -c 'import sys,json;print(json.load(sys.stdin)[\"url\"])'); echo \"\$u\"; echo -n 'now: '; curl -s -o /dev/null -w '%{http_code}\n' \"\$u\"; echo 'waiting 310 s for expiry...'; sleep 310; echo -n 'after expiry: '; curl -s -o /dev/null -w '%{http_code}\n' \"\$u\""
save password-api     curl -sk -X POST "https://$LB_IP/api/admin/check-password" -H 'content-type: application/json' -d '{"password":"recipes2026"}'
echo "done: $EVIDENCE"
