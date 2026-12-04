#!/usr/bin/env bash
# Zero-downtime proof: hammer the Ingress while rolling to a new image, then
# roll back with "kubectl rollout undo". Prints every non-200 response.
#   ./rollout-demo.sh [new_tag]     (default 1.1.0)
set -euo pipefail

NS=devops-task
URL=http://devops-task.localhost:8088/
NEW_TAG=${1:-1.1.0}
IMAGE=ghcr.io/sajedul5/devops-assessment-task

probe() {  # probe <outfile> : one request every ~50 ms until killed
  while true; do
    curl -s -o /dev/null -m 2 -w '%{http_code} ' "${URL}" >> "$1" || echo -n "000 " >> "$1"
    sleep 0.05
  done
}

summary() {  # summary <outfile>
  local total bad
  total=$(wc -w < "$1" | tr -d ' ')
  bad=$(tr ' ' '\n' < "$1" | grep -cv '^200$' || true)
  bad=$(( bad > 0 ? bad - 1 : 0 ))   # trailing empty token
  echo ">>> requests: ${total}, non-200: ${bad}"
}

run_step() {  # run_step <title> <command...>
  local title=$1; shift
  local out; out=$(mktemp)
  echo "\$ curl -s ${URL}"; curl -s "${URL}"; echo
  probe "${out}" & local pid=$!
  echo "\$ $*"; "$@"
  echo "\$ kubectl -n ${NS} rollout status deploy/devops-task"
  kubectl -n "${NS}" rollout status deploy/devops-task --timeout=180s
  sleep 2; kill "${pid}"; wait "${pid}" 2>/dev/null || true
  echo "--- ${title}"; summary "${out}"
  echo "\$ curl -s ${URL}"; curl -s "${URL}"; echo; echo
  rm -f "${out}"
}

echo "\$ kubectl -n ${NS} get deploy devops-task -o wide"
kubectl -n "${NS}" get deploy devops-task -o wide; echo

run_step "rolling update to ${NEW_TAG}" \
  kubectl -n "${NS}" set image deploy/devops-task app="${IMAGE}:${NEW_TAG}"

echo "\$ kubectl -n ${NS} rollout history deploy/devops-task"
kubectl -n "${NS}" rollout history deploy/devops-task

run_step "rollback with rollout undo" \
  kubectl -n "${NS}" rollout undo deploy/devops-task

echo "\$ kubectl -n ${NS} get pods"
kubectl -n "${NS}" get pods
