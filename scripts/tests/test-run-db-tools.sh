#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TARGET_SCRIPT="${REPO_ROOT}/scripts/run-db-tools.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test-run-db-tools.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_BIN="${TMP_DIR}/bin"
mkdir -p "$FAKE_BIN"

cat > "${FAKE_BIN}/terraform" <<'BASHEOF'
#!/usr/bin/env bash
set -euo pipefail

if [ "${MOCK_TF_FAIL:-0}" = "1" ]; then
  exit 1
fi

shift # drop "output"
if [ "$1" = "-raw" ]; then
  key="$2"
  case "$key" in
    db_tools_task_definition_arn) echo "arn:aws:ecs:eu-north-1:123456789012:task-definition/db-tools:1" ;;
    ecs_tasks_sg_id) echo "sg-0123456789abcdef0" ;;
    *) exit 1 ;;
  esac
elif [ "$1" = "-json" ] && [ "$2" = "private_app_subnet_ids" ]; then
  echo '["subnet-aaa","subnet-bbb"]'
else
  exit 1
fi
BASHEOF

cat > "${FAKE_BIN}/aws" <<'BASHEOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "${MOCK_AWS_LOG}"

if [ "$1" = "ecs" ] && [ "$2" = "run-task" ]; then
  echo "${MOCK_TASK_ARN-arn:aws:ecs:eu-north-1:123456789012:task/amster2k2x-test/abc123}"
  exit 0
fi

if [ "$1" = "ecs" ] && [ "$2" = "wait" ]; then
  exit 0
fi

if [ "$1" = "ecs" ] && [ "$2" = "describe-tasks" ]; then
  exit_code="${MOCK_EXIT_CODE-0}"
  if [ "$exit_code" = "null" ]; then
    echo '{"stopCode":"EssentialContainerExited","containers":[{"name":"db-tools","exitCode":null}]}'
  else
    echo "{\"stopCode\":\"EssentialContainerExited\",\"containers\":[{\"name\":\"db-tools\",\"exitCode\":${exit_code}}]}"
  fi
  exit 0
fi

echo "fake aws: unexpected args: $*" >&2
exit 1
BASHEOF
chmod +x "${FAKE_BIN}/terraform" "${FAKE_BIN}/aws"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  echo "PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "FAIL: $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

setup_case() {
  local name="$1"
  CASE_DIR="${TMP_DIR}/${name}"
  mkdir -p "$CASE_DIR"
  export TERRAFORM_BIN="${FAKE_BIN}/terraform"
  export AWS_BIN="${FAKE_BIN}/aws"
  export MOCK_AWS_LOG="${CASE_DIR}/aws.log"
  : > "$MOCK_AWS_LOG"
  unset MOCK_TF_FAIL MOCK_TASK_ARN MOCK_EXIT_CODE || true
}

test_restore_succeeds() {
  setup_case "restore_ok"
  if ! bash "$TARGET_SCRIPT" restore >/dev/null 2>&1; then
    fail "test_restore_succeeds: expected exit 0"
    return
  fi
  if ! grep -q "/scripts/restore.sh" "$MOCK_AWS_LOG"; then
    fail "test_restore_succeeds: expected restore.sh override"
    return
  fi
  pass "test_restore_succeeds"
}

test_backup_succeeds() {
  setup_case "backup_ok"
  if ! bash "$TARGET_SCRIPT" backup >/dev/null 2>&1; then
    fail "test_backup_succeeds: expected exit 0"
    return
  fi
  if ! grep -q "/scripts/backup.sh" "$MOCK_AWS_LOG"; then
    fail "test_backup_succeeds: expected backup.sh override"
    return
  fi
  pass "test_backup_succeeds"
}

test_nonzero_and_null_exit_code_fail() {
  setup_case "exit_nonzero"
  export MOCK_EXIT_CODE=2
  if bash "$TARGET_SCRIPT" backup >/dev/null 2>&1; then
    fail "test_nonzero_and_null_exit_code_fail: expected failure on exitCode=2"
    return
  fi

  setup_case "exit_null"
  export MOCK_EXIT_CODE="null"
  if bash "$TARGET_SCRIPT" backup >/dev/null 2>&1; then
    fail "test_nonzero_and_null_exit_code_fail: expected failure on exitCode=null"
    return
  fi

  pass "test_nonzero_and_null_exit_code_fail"
}

test_missing_task_arn_fails() {
  setup_case "missing_arn"
  export MOCK_TASK_ARN="None"
  if bash "$TARGET_SCRIPT" backup >/dev/null 2>&1; then
    fail "test_missing_task_arn_fails: expected failure on TASK_ARN=None"
    return
  fi

  setup_case "empty_arn"
  export MOCK_TASK_ARN=""
  if bash "$TARGET_SCRIPT" restore >/dev/null 2>&1; then
    fail "test_missing_task_arn_fails: expected failure on empty TASK_ARN"
    return
  fi

  pass "test_missing_task_arn_fails"
}

test_allow_missing_outputs_behavior() {
  setup_case "missing_outputs_skip"
  export MOCK_TF_FAIL=1
  if ! bash "$TARGET_SCRIPT" backup --allow-missing-outputs >/dev/null 2>&1; then
    fail "test_allow_missing_outputs_behavior: expected exit 0 with --allow-missing-outputs"
    return
  fi
  if [ -s "$MOCK_AWS_LOG" ]; then
    fail "test_allow_missing_outputs_behavior: aws should not be called when outputs are missing"
    return
  fi

  setup_case "missing_outputs_fail"
  export MOCK_TF_FAIL=1
  if bash "$TARGET_SCRIPT" backup >/dev/null 2>&1; then
    fail "test_allow_missing_outputs_behavior: expected failure without --allow-missing-outputs"
    return
  fi

  pass "test_allow_missing_outputs_behavior"
}

test_force_allows_task_failures() {
  setup_case "force_none_arn"
  export MOCK_TASK_ARN="None"
  if ! bash "$TARGET_SCRIPT" backup --force >/dev/null 2>&1; then
    fail "test_force_allows_task_failures: expected exit 0 on TASK_ARN=None with --force"
    return
  fi

  setup_case "force_exit_1"
  export MOCK_EXIT_CODE=1
  if ! bash "$TARGET_SCRIPT" backup --force >/dev/null 2>&1; then
    fail "test_force_allows_task_failures: expected exit 0 on exitCode=1 with --force"
    return
  fi

  pass "test_force_allows_task_failures"
}

test_restore_succeeds
test_backup_succeeds
test_nonzero_and_null_exit_code_fail
test_missing_task_arn_fails
test_allow_missing_outputs_behavior
test_force_allows_task_failures

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[ "$FAIL_COUNT" -eq 0 ]
