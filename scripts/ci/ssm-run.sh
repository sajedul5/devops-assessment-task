#!/usr/bin/env bash
# Run a shell command on an EC2 instance through SSM Run Command, wait for it,
# print its output and exit with its status. Used by the deploy workflow.
#   ssm-run.sh <instance-id> <command>
set -euo pipefail

instance_id=${1:?instance id required}
command=${2:?command required}

params=$(jq -cn --arg c "${command}" '{commands: [$c]}')
command_id=$(aws ssm send-command \
  --instance-ids "${instance_id}" \
  --document-name AWS-RunShellScript \
  --comment "github-actions ${GITHUB_RUN_ID:-manual}" \
  --timeout-seconds 600 \
  --parameters "${params}" \
  --query Command.CommandId --output text)
echo "SSM command ${command_id} sent to ${instance_id}: ${command}"

# Poll until the command finishes (the built-in waiter gives up after 100s).
status=Pending
for _ in $(seq 1 120); do
  status=$(aws ssm get-command-invocation --command-id "${command_id}" --instance-id "${instance_id}" \
    --query Status --output text 2>/dev/null || echo Pending)
  case "${status}" in
    Pending|InProgress|Delayed) sleep 5 ;;
    *) break ;;
  esac
done

aws ssm get-command-invocation --command-id "${command_id}" --instance-id "${instance_id}" \
  --query '[StandardOutputContent, StandardErrorContent]' --output text || true

echo "SSM status: ${status}"
[[ "${status}" == "Success" ]]
