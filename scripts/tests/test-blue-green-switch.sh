#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TARGET_SCRIPT="${REPO_ROOT}/scripts/blue-green-switch.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test-blue-green-switch.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_BIN="${TMP_DIR}/bin"
mkdir -p "$FAKE_BIN"

cat > "${FAKE_BIN}/docker" <<'BASHEOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "${MOCK_DOCKER_LOG}"

if [[ "$*" == *"nginx -t"* ]]; then
  exit "${MOCK_NGINX_T_EXIT:-0}"
fi

if [[ "$*" == *"nginx -s reload"* ]]; then
  exit "${MOCK_NGINX_RELOAD_EXIT:-0}"
fi

echo "fake docker: unexpected args: $*" >&2
exit 1
BASHEOF
chmod +x "${FAKE_BIN}/docker"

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

get_inode() {
  python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"
}

setup_case() {
  local name="$1"
  CASE_DIR="${TMP_DIR}/${name}"
  mkdir -p "$CASE_DIR"
  CONF_FILE="${CASE_DIR}/nginx.conf"
  export DOCKER_BIN="${FAKE_BIN}/docker"
  export MOCK_DOCKER_LOG="${CASE_DIR}/docker.log"
  : > "$MOCK_DOCKER_LOG"
  unset MOCK_NGINX_T_EXIT MOCK_NGINX_RELOAD_EXIT || true
}

test_normal_swap_preserves_inode_and_targets_only_service() {
  setup_case "normal_swap"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave-bedolaga-telegram-bot {
    server remnawave-bot-blue:8080;
}

upstream bot_account {
    server remnawave-bot-account-blue:80;
}
CONF

  local inode_before inode_after
  inode_before="$(get_inode "$CONF_FILE")"

  if ! NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave-bot" TARGET_SLOT="green" CONTAINER_PORT="8080" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_normal_swap_preserves_inode_and_targets_only_service: script failed"
    return
  fi

  inode_after="$(get_inode "$CONF_FILE")"
  if [[ "$inode_before" != "$inode_after" ]]; then
    fail "test_normal_swap_preserves_inode_and_targets_only_service: inode changed ($inode_before -> $inode_after)"
    return
  fi

  if ! grep -q "server remnawave-bot-green:8080;" "$CONF_FILE"; then
    fail "test_normal_swap_preserves_inode_and_targets_only_service: bot upstream not switched to green"
    return
  fi

  if ! grep -q "server remnawave-bot-account-blue:80;" "$CONF_FILE"; then
    fail "test_normal_swap_preserves_inode_and_targets_only_service: cabinet upstream was modified unexpectedly"
    return
  fi

  local calls
  calls="$(cat "$MOCK_DOCKER_LOG")"
  if ! grep -q "exec nginx nginx -t" "$MOCK_DOCKER_LOG" || ! grep -q "exec nginx nginx -s reload" "$MOCK_DOCKER_LOG"; then
    fail "test_normal_swap_preserves_inode_and_targets_only_service: unexpected docker calls: $calls"
    return
  fi

  pass "test_normal_swap_preserves_inode_and_targets_only_service"
}

test_extra_whitespace_swaps_cleanly() {
  setup_case "extra_whitespace"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave {
    server   remnawave-blue:3000;
}
CONF

  if ! NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave" TARGET_SLOT="green" CONTAINER_PORT="3000" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_extra_whitespace_swaps_cleanly: script failed"
    return
  fi

  if ! grep -q "server remnawave-green:3000;" "$CONF_FILE"; then
    fail "test_extra_whitespace_swaps_cleanly: upstream not switched to green"
    return
  fi

  pass "test_extra_whitespace_swaps_cleanly"
}

test_unmatched_upstream_fails_without_calling_docker() {
  setup_case "unmatched"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave {
    server remnawave-blue:9999;
}
CONF

  local before_content inode_before inode_after
  before_content="$(cat "$CONF_FILE")"
  inode_before="$(get_inode "$CONF_FILE")"

  if NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave" TARGET_SLOT="green" CONTAINER_PORT="3000" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_unmatched_upstream_fails_without_calling_docker: expected non-zero exit"
    return
  fi

  inode_after="$(get_inode "$CONF_FILE")"
  if [[ "$inode_before" != "$inode_after" ]] || [[ "$(cat "$CONF_FILE")" != "$before_content" ]]; then
    fail "test_unmatched_upstream_fails_without_calling_docker: nginx.conf was modified"
    return
  fi

  if [[ -s "$MOCK_DOCKER_LOG" ]]; then
    fail "test_unmatched_upstream_fails_without_calling_docker: docker should not have been called"
    return
  fi

  pass "test_unmatched_upstream_fails_without_calling_docker"
}

test_nginx_t_failure_restores_backup_in_place() {
  setup_case "nginx_t_fail"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave {
    server remnawave-blue:3000;
}
CONF

  local before_content inode_before inode_after
  before_content="$(cat "$CONF_FILE")"
  inode_before="$(get_inode "$CONF_FILE")"
  export MOCK_NGINX_T_EXIT=1

  if NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave" TARGET_SLOT="green" CONTAINER_PORT="3000" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_nginx_t_failure_restores_backup_in_place: expected non-zero exit"
    return
  fi

  inode_after="$(get_inode "$CONF_FILE")"
  if [[ "$inode_before" != "$inode_after" ]] || [[ "$(cat "$CONF_FILE")" != "$before_content" ]]; then
    fail "test_nginx_t_failure_restores_backup_in_place: backup not restored in place"
    return
  fi

  if grep -q "nginx -s reload" "$MOCK_DOCKER_LOG"; then
    fail "test_nginx_t_failure_restores_backup_in_place: reload should not run after nginx -t failure"
    return
  fi

  pass "test_nginx_t_failure_restores_backup_in_place"
}

test_nginx_reload_failure_restores_backup_in_place() {
  setup_case "nginx_reload_fail"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave {
    server remnawave-blue:3000;
}
CONF

  local before_content inode_before inode_after
  before_content="$(cat "$CONF_FILE")"
  inode_before="$(get_inode "$CONF_FILE")"
  export MOCK_NGINX_T_EXIT=0
  export MOCK_NGINX_RELOAD_EXIT=1

  if NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave" TARGET_SLOT="green" CONTAINER_PORT="3000" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_nginx_reload_failure_restores_backup_in_place: expected non-zero exit"
    return
  fi

  inode_after="$(get_inode "$CONF_FILE")"
  if [[ "$inode_before" != "$inode_after" ]] || [[ "$(cat "$CONF_FILE")" != "$before_content" ]]; then
    fail "test_nginx_reload_failure_restores_backup_in_place: backup not restored in place"
    return
  fi

  pass "test_nginx_reload_failure_restores_backup_in_place"
}

test_invalid_target_slot_fails_early() {
  setup_case "invalid_slot"
  cat > "$CONF_FILE" <<'CONF'
upstream remnawave {
    server remnawave-blue:3000;
}
CONF

  local before_content
  before_content="$(cat "$CONF_FILE")"

  if NGINX_CONFIG="$CONF_FILE" SERVICE="remnawave" TARGET_SLOT="yellow" CONTAINER_PORT="3000" \
    bash "$TARGET_SCRIPT" >/dev/null 2>&1; then
    fail "test_invalid_target_slot_fails_early: expected non-zero exit"
    return
  fi

  if [[ "$(cat "$CONF_FILE")" != "$before_content" ]]; then
    fail "test_invalid_target_slot_fails_early: nginx.conf was modified"
    return
  fi

  if [[ -s "$MOCK_DOCKER_LOG" ]]; then
    fail "test_invalid_target_slot_fails_early: docker should not have been called"
    return
  fi

  pass "test_invalid_target_slot_fails_early"
}

test_normal_swap_preserves_inode_and_targets_only_service
test_extra_whitespace_swaps_cleanly
test_unmatched_upstream_fails_without_calling_docker
test_nginx_t_failure_restores_backup_in_place
test_nginx_reload_failure_restores_backup_in_place
test_invalid_target_slot_fails_early

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[[ "$FAIL_COUNT" -eq 0 ]]
