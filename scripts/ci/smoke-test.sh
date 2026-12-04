#!/usr/bin/env bash
# Smoke test a deployed app from outside: /health must return 200 and / must
# return the expected JSON. Retries for up to ~60s.
#   smoke-test.sh <base-url>
set -euo pipefail

base_url=${1:?base url required}
base_url=${base_url%/}

for attempt in $(seq 1 12); do
  health=$(curl -fsS -m 5 "${base_url}/health" 2>&1 || true)
  root=$(curl -fsS -m 5 "${base_url}/" 2>&1 || true)
  if [[ "${health}" == *'"status":"ok"'* && "${root}" == *'Hello from DevOps Task!'* ]]; then
    echo "smoke test passed (attempt ${attempt}): ${root}"
    exit 0
  fi
  echo "attempt ${attempt} failed, retrying in 5s"
  sleep 5
done
echo "::error::smoke test failed for ${base_url}"
exit 1
