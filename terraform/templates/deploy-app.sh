#!/usr/bin/env bash
#
# deploy-app.sh - run a new app image on this host, verify it, roll back on failure.
# Installed to /usr/local/bin by EC2 user data; invoked by GitHub Actions via SSM.
#
#   deploy-app.sh <image>      deploy <image>; auto-rollback if /health fails
#   deploy-app.sh --rollback   go back to the previously deployed image
#   deploy-app.sh --status     print current / previous image
#
# Exit codes: 0 deployed, 1 new image unhealthy (rolled back), 2 aborted/usage error.

set -euo pipefail

# Overridable only so the script can be tested locally (see README).
readonly STATE_DIR="${DEPLOY_STATE_DIR:-/etc/devops-task}"
readonly HOST_PORT="${DEPLOY_HOST_PORT:-80}"
readonly NAME="${DEPLOY_CONTAINER_NAME:-app}"
readonly HEALTH_URL="http://127.0.0.1:${HOST_PORT}/health"
readonly HEALTH_TRIES=30   # x 2s = 60s for the new container to become healthy

# shellcheck source=/dev/null
source "${STATE_DIR}/deploy.conf"   # AWS_REGION, LOG_GROUP

# Container logs -> CloudWatch Logs (group has a retention policy, see Terraform).
LOG_ARGS=(--log-driver awslogs
  --log-opt "awslogs-region=${AWS_REGION}"
  --log-opt "awslogs-group=${LOG_GROUP}"
  --log-opt "awslogs-stream=app-$(hostname)")
[[ "${LOG_GROUP}" == "local" ]] && LOG_ARGS=(--log-driver json-file)

log() { echo "[deploy] $(date -u +%H:%M:%S) $*"; }

current_image()  { cat "${STATE_DIR}/current-image"  2>/dev/null || true; }
previous_image() { cat "${STATE_DIR}/previous-image" 2>/dev/null || true; }
exists()         { docker container inspect "$1" >/dev/null 2>&1; }

run_container() {
  docker run -d --name "${NAME}" \
    --restart unless-stopped \
    -p "${HOST_PORT}:8080" \
    --env-file "${STATE_DIR}/app.env" \
    --read-only --tmpfs /tmp \
    --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.5 \
    --stop-timeout 15 \
    "${LOG_ARGS[@]}" \
    "$1" >/dev/null
}

wait_healthy() {
  local i
  for (( i = 1; i <= HEALTH_TRIES; i++ )); do
    if curl -fsS -m 2 "${HEALTH_URL}" >/dev/null 2>&1; then
      log "health check passed after ${i} attempt(s)"
      return 0
    fi
    sleep 2
  done
  return 1
}

deploy() {
  local new=$1 old
  old=$(current_image)
  log "deploying ${new} (current: ${old:-none})"
  # Note: set -e does not apply inside a function called with "||", so every
  # step that must stop the deploy is checked explicitly.
  # Pull first: if the image is missing, abort without touching the live app.
  if ! docker pull --quiet "${new}" >/dev/null && ! docker image inspect "${new}" >/dev/null 2>&1; then
    log "ABORT: cannot pull ${new}; ${old:-nothing} keeps running"
    return 2
  fi

  # Keep the old container (stopped) until the new one is proven healthy.
  docker rm -f "${NAME}-previous" >/dev/null 2>&1 || true
  if exists "${NAME}"; then
    docker rename "${NAME}" "${NAME}-previous" || { log "ABORT: rename failed"; return 2; }
    docker stop -t 15 "${NAME}-previous" >/dev/null   # SIGTERM -> graceful shutdown
  fi

  if run_container "${new}" && wait_healthy; then
    docker rm -f "${NAME}-previous" >/dev/null 2>&1 || true
    [[ -n "${old}" && "${old}" != "${new}" ]] && echo "${old}" > "${STATE_DIR}/previous-image"
    echo "${new}" > "${STATE_DIR}/current-image"
    docker image prune -af --filter "until=168h" >/dev/null 2>&1 || true
    log "SUCCESS: ${new} is live"
    return 0
  fi

  log "FAILED: ${new} did not become healthy, last logs:"
  docker logs --tail 30 "${NAME}" 2>&1 || true
  docker rm -f "${NAME}" >/dev/null 2>&1 || true
  if exists "${NAME}-previous"; then
    docker rename "${NAME}-previous" "${NAME}"
    docker start "${NAME}" >/dev/null
    if wait_healthy; then
      log "ROLLED BACK to ${old}"
    else
      log "ROLLBACK ALSO UNHEALTHY - manual action needed"
    fi
  else
    log "no previous container to roll back to"
  fi
  return 1
}

# One deploy at a time per host. CI runs are already serialised by a GitHub
# concurrency group, but a manual SSM/Session Manager run is not. Without this
# lock, a second deploy's "docker rm -f app-previous" can delete the first
# deploy's rollback target.
if [[ "${1:-}" != "--status" ]]; then
  exec 9>"${STATE_DIR}/deploy.lock"
  if ! flock -w 300 9; then
    log "ABORT: another deploy is still running after 300s"
    exit 2
  fi
fi

case "${1:-}" in
  --rollback)
    prev=$(previous_image)
    [[ -n "${prev}" ]] || { log "no previous image recorded"; exit 2; }
    deploy "${prev}" || exit $? ;;
  --status)
    echo "current:  $(current_image)"
    echo "previous: $(previous_image)" ;;
  ""|-h|--help)
    sed -n '3,11p' "$0"; exit 2 ;;
  *)
    deploy "$1" || exit $? ;;
esac
