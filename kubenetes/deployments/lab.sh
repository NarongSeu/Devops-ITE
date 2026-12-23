#!/usr/bin/env bash
# Usage: ./lab.sh <up|test|down> <lab|all>   |   ./lab.sh status   |   ./lab.sh clean
# Labs: basic-pvc reclaim-policy manual-pv notes-api fullstack backup
set -euo pipefail

NS="${NS:-lab}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABS=(basic-pvc reclaim-policy manual-pv notes-api fullstack backup)

if ! kubectl version --request-timeout=5s >/dev/null 2>&1; then
  [ -f /etc/rancher/k3s/k3s.yaml ] && export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

k()    { kubectl -n "$NS" "$@"; }
log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*"; exit 1; }
ensure_ns() { kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }

# ---- basic-pvc
up_basic-pvc() { k apply -f "$DIR/basic-pvc/"; k wait --for=condition=ready pod/lab1-pod --timeout=90s; }
test_basic-pvc() {
  k exec lab1-pod -- cat /data/log.txt
  k delete pod lab1-pod --wait=true
  k apply -f "$DIR/basic-pvc/pod.yaml"
  k wait --for=condition=ready pod/lab1-pod --timeout=90s
  local n; n=$(k exec lab1-pod -- wc -l /data/log.txt | awk '{print $1}')
  [ "$n" -ge 2 ] && ok "data survived pod deletion ($n log lines)" || fail "data lost"
}
down_basic-pvc() { k delete -f "$DIR/basic-pvc/" --ignore-not-found; }

# ---- reclaim-policy
up_reclaim-policy() {
  kubectl apply -f "$DIR/reclaim-policy/storageclass-retain.yaml"
  k apply -f "$DIR/reclaim-policy/pvc.yaml" -f "$DIR/reclaim-policy/pod.yaml"
  k wait --for=condition=ready pod/retain-pod --timeout=90s
}
test_reclaim-policy() {
  local pv; pv=$(k get pvc retain-pvc -o jsonpath='{.spec.volumeName}')
  log "PV behind the claim: $pv"
  k delete pod retain-pod --wait=true
  k delete pvc retain-pvc --wait=true
  local phase; phase=$(kubectl get pv "$pv" -o jsonpath='{.status.phase}')
  [ "$phase" = "Released" ] && ok "PV $pv is Released, data kept on disk" || fail "expected Released, got $phase"
  echo "Make it reusable: kubectl patch pv $pv -p '{\"spec\":{\"claimRef\": null}}'"
}
down_reclaim-policy() {
  k delete -f "$DIR/reclaim-policy/pod.yaml" -f "$DIR/reclaim-policy/pvc.yaml" --ignore-not-found
  kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="local-retain")]}{.metadata.name}{"\n"}{end}' | xargs -r kubectl delete pv
  kubectl delete -f "$DIR/reclaim-policy/storageclass-retain.yaml" --ignore-not-found
}

# ---- manual-pv
up_manual-pv() { kubectl apply -f "$DIR/manual-pv/pv.yaml"; k apply -f "$DIR/manual-pv/pvc.yaml"; sleep 3; }
test_manual-pv() {
  local bound; bound=$(k get pvc pick-backend -o jsonpath='{.spec.volumeName}')
  [ "$bound" = "pv-small" ] && ok "pick-backend bound to pv-small via label selector" || fail "bound to '$bound'"
  k apply -f "$DIR/manual-pv/pvc-broken.yaml"; sleep 3
  local phase; phase=$(k get pvc broken-pvc -o jsonpath='{.status.phase}')
  [ "$phase" = "Pending" ] && ok "broken-pvc is Pending (expected). Debug: kubectl -n $NS describe pvc broken-pvc" || fail "unexpected: $phase"
}
down_manual-pv() {
  k delete -f "$DIR/manual-pv/pvc.yaml" -f "$DIR/manual-pv/pvc-broken.yaml" --ignore-not-found
  kubectl delete -f "$DIR/manual-pv/pv.yaml" --ignore-not-found
}

# ---- notes-api
up_notes-api() { k apply -f "$DIR/notes-api/"; k rollout status deploy/notes --timeout=180s; }
test_notes-api() {
  k exec deploy/notes -- wget -qO- --post-data="first note" http://localhost:3000 >/dev/null
  k exec deploy/notes -- wget -qO- --post-data="second note" http://localhost:3000 >/dev/null
  log "restarting the backend pod"
  k rollout restart deploy/notes
  k rollout status deploy/notes --timeout=180s
  local out; out=$(k exec deploy/notes -- wget -qO- http://localhost:3000)
  echo "$out"
  echo "$out" | grep -q "second note" && ok "notes survived the restart" || fail "notes lost"
}
down_notes-api() { k delete -f "$DIR/notes-api/" --ignore-not-found; }

# ---- fullstack
up_fullstack() {
  k apply -f "$DIR/fullstack/postgres-secret.yaml" -f "$DIR/fullstack/postgres-headless-svc.yaml" -f "$DIR/fullstack/postgres-statefulset.yaml"
  k rollout status sts/postgres --timeout=240s
  if grep -q "your-dockerhub-user" "$DIR/fullstack/spring-product-dpl.yaml"; then
    echo "NOTE: skipping Spring backend; set a real image in fullstack/spring-product-dpl.yaml"
  else
    k apply -f "$DIR/fullstack/spring-uploads-pvc.yaml" -f "$DIR/fullstack/spring-product-dpl.yaml" -f "$DIR/fullstack/spring-product-svc.yaml"
    k rollout status deploy/spring-product --timeout=300s
  fi
}
psql_q() { k exec postgres-0 -- psql -U appuser -d productdb -tAc "$1"; }
test_fullstack() {
  psql_q "create table if not exists t(id int);" >/dev/null
  psql_q "insert into t values (1),(2);" >/dev/null
  local before; before=$(psql_q "select count(*) from t;")
  log "rows before delete: $before. Deleting postgres-0"
  k delete pod postgres-0 --wait=true
  k rollout status sts/postgres --timeout=240s
  local after; after=$(psql_q "select count(*) from t;")
  [ "$after" -ge "$before" ] && ok "Postgres kept $after rows after pod deletion" || fail "data lost"
  k get pvc
}
down_fullstack() {
  k delete -f "$DIR/fullstack/" --ignore-not-found
  k delete pvc pgdata-postgres-0 --ignore-not-found
}

# ---- backup
up_backup() {
  k get pvc notes-pvc >/dev/null 2>&1 || { echo "backup needs notes-api first"; up_notes-api; }
  k apply -f "$DIR/backup/backup-pvc.yaml" -f "$DIR/backup/notes-backup-cronjob.yaml"
}
test_backup() {
  k delete job notes-backup-manual --ignore-not-found
  k create job notes-backup-manual --from=cronjob/notes-backup
  k wait --for=condition=complete job/notes-backup-manual --timeout=120s && ok "backup job completed" || fail "backup job failed"
}
down_backup() {
  k delete job notes-backup-manual --ignore-not-found
  k delete -f "$DIR/backup/notes-backup-cronjob.yaml" -f "$DIR/backup/backup-pvc.yaml" --ignore-not-found
  k delete cronjob postgres-backup --ignore-not-found
}

run() {
  local fn="$1_$2"
  declare -F "$fn" >/dev/null || { echo "unknown lab: $2 (labs: ${LABS[*]})"; exit 1; }
  log "$1 $2"; "$fn"
}
each() {
  if [ "$2" = "all" ]; then
    if [ "$1" = "down" ]; then for ((i=${#LABS[@]}-1; i>=0; i--)); do run down "${LABS[$i]}"; done
    else for l in "${LABS[@]}"; do run "$1" "$l"; done; fi
  else run "$1" "$2"; fi
}

cmd="${1:-help}"; lab="${2:-}"
case "$cmd" in
  up|test|down) [ -n "$lab" ] || { echo "usage: $0 $cmd <lab|all>"; exit 1; }; ensure_ns; each "$cmd" "$lab" ;;
  status) k get pods,pvc -o wide; echo; kubectl get pv; echo; kubectl get sc ;;
  clean)
    kubectl delete namespace "$NS" --ignore-not-found
    kubectl delete pv pv-small pv-big --ignore-not-found
    kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="local-retain")]}{.metadata.name}{"\n"}{end}' | xargs -r kubectl delete pv
    kubectl delete sc local-retain --ignore-not-found
    echo "Optional: sudo rm -rf /mnt/lab" ;;
  *) sed -n '2,3p' "$0" ;;
esac
