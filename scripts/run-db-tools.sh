#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-}"
shift || true

ALLOW_MISSING_OUTPUTS=false
FORCE=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    --allow-missing-outputs)
      ALLOW_MISSING_OUTPUTS=true
      ;;
    --force)
      FORCE=true
      ;;
    *)
      echo "Usage: $0 <restore|backup> [--allow-missing-outputs] [--force]" >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$MODE" != "restore" ] && [ "$MODE" != "backup" ]; then
  echo "Usage: $0 <restore|backup> [--allow-missing-outputs] [--force]" >&2
  exit 2
fi

AWS_BIN="${AWS_BIN:-aws}"
TERRAFORM_BIN="${TERRAFORM_BIN:-terraform}"
ECS_CLUSTER="${ECS_CLUSTER:-amster2k2x-test}"

if ! TASK_DEF="$("$TERRAFORM_BIN" output -raw db_tools_task_definition_arn 2>/dev/null)" \
  || ! SUBNETS="$("$TERRAFORM_BIN" output -json private_app_subnet_ids 2>/dev/null | jq -r 'join(",")')" \
  || ! SG="$("$TERRAFORM_BIN" output -raw ecs_tasks_sg_id 2>/dev/null)"; then
  if [ "$ALLOW_MISSING_OUTPUTS" = "true" ]; then
    echo "::warning::db-tools outputs not in state (partial or failed apply) - skipping ${MODE}"
    exit 0
  fi
  echo "::error::Failed to read db-tools Terraform outputs"
  exit 1
fi

OVERRIDES="{\"containerOverrides\":[{\"name\":\"db-tools\",\"command\":[\"/scripts/${MODE}.sh\"]}]}"

TASK_ARN="$("$AWS_BIN" ecs run-task \
  --cluster "$ECS_CLUSTER" \
  --task-definition "$TASK_DEF" \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
  --overrides "$OVERRIDES" \
  --query 'tasks[0].taskArn' \
  --output text)"

if [ -z "$TASK_ARN" ] || [ "$TASK_ARN" = "None" ]; then
  echo "::error::run-task did not start a ${MODE} task"
  [ "$FORCE" = "true" ] && exit 0 || exit 1
fi

echo "db-tools ${MODE} task: $TASK_ARN"
"$AWS_BIN" ecs wait tasks-stopped --cluster "$ECS_CLUSTER" --tasks "$TASK_ARN"

DETAILS="$("$AWS_BIN" ecs describe-tasks \
  --cluster "$ECS_CLUSTER" \
  --tasks "$TASK_ARN" \
  --query 'tasks[0].{stopCode:stopCode,stoppedReason:stoppedReason,containers:containers[*].{name:name,exitCode:exitCode,reason:reason}}' \
  --output json)"
echo "$DETAILS"

EXIT_CODE="$(echo "$DETAILS" | jq -r '.containers[0].exitCode')"
if [ -z "$EXIT_CODE" ] || [ "$EXIT_CODE" = "null" ] || [ "$EXIT_CODE" != "0" ]; then
  echo "::error::db-tools ${MODE} failed — exitCode: $EXIT_CODE"
  [ "$FORCE" = "true" ] && exit 0 || exit 1
fi

echo "db-tools ${MODE} complete."
