#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TARGET_SCRIPT="${REPO_ROOT}/scripts/reregister-telegram-webhook.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test-reregister-webhook.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_BIN="${TMP_DIR}/bin"
PYLIB="${TMP_DIR}/pylib"
mkdir -p "$FAKE_BIN" "$PYLIB"

cat > "${PYLIB}/sitecustomize.py" <<'PYEOF'
import io
import json
import os
import urllib.error
import urllib.request

_ORIG_URLOPEN = urllib.request.urlopen


class _FakeResponse:
    def __init__(self, status: int, body_bytes: bytes):
        self.status = status
        self._buf = io.BytesIO(body_bytes)

    def read(self, n: int = -1) -> bytes:
        return self._buf.read(n)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return False


def _fake_urlopen(req, timeout=None):
    req_log = os.environ["MOCK_REQ_LOG"]
    resp_file = os.environ["MOCK_RESPONSES_FILE"]
    idx_file = os.environ["MOCK_INDEX_FILE"]

    if isinstance(req, str):
        req = urllib.request.Request(req, method="GET")

    body_data = None
    if req.data is not None:
        raw = req.data.decode("utf-8") if isinstance(req.data, (bytes, bytearray)) else str(req.data)
        try:
            body_data = json.loads(raw)
        except Exception:
            body_data = raw

    entry = {
        "method": req.get_method(),
        "url": req.full_url,
        "body": body_data,
    }
    with open(req_log, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry) + "\n")

    with open(resp_file, "r", encoding="utf-8") as fh:
        responses = json.load(fh)

    idx = 0
    if os.path.exists(idx_file):
        with open(idx_file, "r", encoding="utf-8") as fh:
            idx = int(fh.read().strip() or "0")

    with open(idx_file, "w", encoding="utf-8") as fh:
        fh.write(str(idx + 1))

    if idx >= len(responses):
        raise AssertionError(f"Unexpected HTTP request #{idx + 1}: {entry}")

    spec = responses[idx]
    kind = spec.get("type", "json")
    if kind == "url_error":
        raise urllib.error.URLError(spec.get("reason", "mock network error"))
    if kind == "http_error":
        status = int(spec.get("status", 500))
        payload = spec.get("body", "error")
        if not isinstance(payload, str):
            payload = json.dumps(payload)
        raise urllib.error.HTTPError(
            req.full_url,
            status,
            f"HTTP {status}",
            {},
            io.BytesIO(payload.encode("utf-8")),
        )

    status = int(spec.get("status", 200))
    payload = spec.get("body", {"ok": True})
    if not isinstance(payload, str):
        payload = json.dumps(payload)
    return _FakeResponse(status, payload.encode("utf-8"))


if os.environ.get("MOCK_RESPONSES_FILE"):
    urllib.request.urlopen = _fake_urlopen
PYEOF

cat > "${FAKE_BIN}/docker" <<'BASHEOF'
#!/usr/bin/env bash
set -euo pipefail

cmd="${1:-}"
shift || true

case "$cmd" in
  inspect)
    echo "${MOCK_CONTAINER_RUNNING:-true}"
    exit 0
    ;;
  exec)
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -i|-t|-it)
          shift
          ;;
        -e)
          shift
          export "${1?}"
          shift
          ;;
        *)
          # first positional is container name
          shift
          break
          ;;
      esac
    done
    # remaining args: <python_bin> -
    # Map MOCK_* container env vars into the simulated container process
    env \
      -u BOT_TOKEN -u TELEGRAM_BOT_TOKEN -u WEBHOOK_URL -u WEBHOOK_PATH \
      -u WEBHOOK_SECRET_TOKEN -u BOT_RUN_MODE \
      PYTHONPATH="${MOCK_PYLIB}" \
      ${MOCK_BOT_TOKEN+BOT_TOKEN="$MOCK_BOT_TOKEN"} \
      ${MOCK_TELEGRAM_BOT_TOKEN+TELEGRAM_BOT_TOKEN="$MOCK_TELEGRAM_BOT_TOKEN"} \
      ${MOCK_WEBHOOK_URL+WEBHOOK_URL="$MOCK_WEBHOOK_URL"} \
      ${MOCK_WEBHOOK_PATH+WEBHOOK_PATH="$MOCK_WEBHOOK_PATH"} \
      ${MOCK_WEBHOOK_SECRET_TOKEN+WEBHOOK_SECRET_TOKEN="$MOCK_WEBHOOK_SECRET_TOKEN"} \
      ${MOCK_BOT_RUN_MODE+BOT_RUN_MODE="$MOCK_BOT_RUN_MODE"} \
      python3 -
    ;;
  *)
    echo "fake docker: unsupported subcommand: $cmd" >&2
    exit 1
    ;;
esac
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

setup_case() {
  local name="$1"
  CASE_DIR="${TMP_DIR}/${name}"
  mkdir -p "$CASE_DIR"
  export MOCK_PYLIB="$PYLIB"
  export MOCK_REQ_LOG="${CASE_DIR}/requests.jsonl"
  export MOCK_RESPONSES_FILE="${CASE_DIR}/responses.json"
  export MOCK_INDEX_FILE="${CASE_DIR}/resp.idx"
  : > "$MOCK_REQ_LOG"
  rm -f "$MOCK_INDEX_FILE"
  export DOCKER_BIN="${FAKE_BIN}/docker"
  export PYTHON_BIN="python"
  export TG_RETRY_DELAY="0"
  export TG_MAX_ATTEMPTS="3"
  unset MOCK_CONTAINER_RUNNING MOCK_BOT_TOKEN MOCK_TELEGRAM_BOT_TOKEN \
    MOCK_WEBHOOK_URL MOCK_WEBHOOK_PATH MOCK_WEBHOOK_SECRET_TOKEN MOCK_BOT_RUN_MODE || true
}

test_snapshot_saves_fields_with_0600_perms() {
  setup_case "snapshot_ok"
  export MOCK_CONTAINER_RUNNING="true"
  export MOCK_BOT_TOKEN="123456:ABC-SECRET-TOKEN"
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {
    "type": "json",
    "status": 200,
    "body": {
      "ok": true,
      "result": {
        "url": "https://bot.example.com/webhook",
        "has_custom_certificate": false,
        "pending_update_count": 0,
        "max_connections": 40,
        "allowed_updates": ["message", "callback_query"]
      }
    }
  }
]
JSON

  local snap="${CASE_DIR}/snap.json"
  local out_log="${CASE_DIR}/out.log"
  if ! bash "$TARGET_SCRIPT" snapshot remnawave-bot-blue "$snap" >"$out_log" 2>&1; then
    cat "$out_log" >&2
    fail "test_snapshot_saves_fields_with_0600_perms: exited non-zero"
    return
  fi

  if [ ! -f "$snap" ]; then
    fail "test_snapshot_saves_fields_with_0600_perms: snapshot file not created"
    return
  fi

  local perms
  perms="$(python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$snap")"
  if [ "$perms" != "0o600" ]; then
    fail "test_snapshot_saves_fields_with_0600_perms: expected 0o600, got $perms"
    return
  fi

  if grep -q "123456:ABC-SECRET-TOKEN" "$snap" "$out_log"; then
    fail "test_snapshot_saves_fields_with_0600_perms: BOT_TOKEN leaked"
    return
  fi

  if ! python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d == {
    "url": "https://bot.example.com/webhook",
    "allowed_updates": ["message", "callback_query"],
    "max_connections": 40,
}, d
' "$snap"; then
    fail "test_snapshot_saves_fields_with_0600_perms: unexpected snapshot JSON: $(cat "$snap")"
    return
  fi

  pass "test_snapshot_saves_fields_with_0600_perms"
}

test_snapshot_skips_when_container_not_running() {
  setup_case "snapshot_stopped"
  export MOCK_CONTAINER_RUNNING="false"
  echo "[]" > "$MOCK_RESPONSES_FILE"

  local snap="${CASE_DIR}/snap.json"
  if ! bash "$TARGET_SCRIPT" snapshot remnawave-bot-blue "$snap" >/dev/null 2>&1; then
    fail "test_snapshot_skips_when_container_not_running: expected exit 0"
    return
  fi

  if [ -e "$snap" ]; then
    fail "test_snapshot_skips_when_container_not_running: snapshot file should not exist"
    return
  fi

  pass "test_snapshot_skips_when_container_not_running"
}

test_snapshot_preserves_existing_file_on_empty_or_error() {
  setup_case "snapshot_preserve"
  export MOCK_CONTAINER_RUNNING="true"
  export MOCK_BOT_TOKEN="123456:ABC-SECRET-TOKEN"
  local snap="${CASE_DIR}/snap.json"
  echo '{"url":"https://saved.example.com/webhook","allowed_updates":["message"]}' > "$snap"

  # Case A: empty url from getWebhookInfo
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[{"type": "json", "status": 200, "body": {"ok": true, "result": {"url": ""}}}]
JSON
  bash "$TARGET_SCRIPT" snapshot remnawave-bot-blue "$snap" >/dev/null 2>&1
  if ! grep -q "https://saved.example.com/webhook" "$snap"; then
    fail "test_snapshot_preserves_existing_file_on_empty_or_error: overwritten on empty url"
    return
  fi

  # Case B: HTTP 500 error
  rm -f "$MOCK_INDEX_FILE"
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[{"type": "http_error", "status": 500, "body": "Internal Error"}]
JSON
  bash "$TARGET_SCRIPT" snapshot remnawave-bot-blue "$snap" >/dev/null 2>&1
  if ! grep -q "https://saved.example.com/webhook" "$snap"; then
    fail "test_snapshot_preserves_existing_file_on_empty_or_error: overwritten on HTTP 500"
    return
  fi

  pass "test_snapshot_preserves_existing_file_on_empty_or_error"
}

test_restore_sends_url_secret_snapshot_and_verifies() {
  setup_case "restore_full"
  export MOCK_BOT_TOKEN="999:REAL-BOT-TOKEN"
  export MOCK_WEBHOOK_URL="https://cabinet.example.com"
  export MOCK_WEBHOOK_PATH="/webhook"
  export MOCK_WEBHOOK_SECRET_TOKEN="my-webhook-secret"
  local snap="${CASE_DIR}/snap.json"
  echo '{"url":"https://old.example.com/webhook","allowed_updates":["message","pre_checkout_query"],"max_connections":80}' > "$snap"

  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {"type": "json", "status": 200, "body": {"ok": true, "result": true}},
  {"type": "json", "status": 200, "body": {"ok": true, "result": {"url": "https://cabinet.example.com/webhook"}}}
]
JSON

  local out_log="${CASE_DIR}/out.log"
  if ! bash "$TARGET_SCRIPT" restore remnawave-bot-green "$snap" >"$out_log" 2>&1; then
    cat "$out_log" >&2
    fail "test_restore_sends_url_secret_snapshot_and_verifies: exited non-zero"
    return
  fi

  if [ -e "$snap" ]; then
    fail "test_restore_sends_url_secret_snapshot_and_verifies: snapshot file was not cleaned up"
    return
  fi

  if grep -qE "999:REAL-BOT-TOKEN|my-webhook-secret" "$out_log"; then
    fail "test_restore_sends_url_secret_snapshot_and_verifies: secret leaked to output"
    return
  fi

  if ! python3 -c '
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1])]
assert len(reqs) == 2, reqs
assert reqs[0]["method"] == "POST"
assert reqs[0]["url"].endswith("/bot999:REAL-BOT-TOKEN/setWebhook")
assert reqs[0]["body"] == {
    "url": "https://cabinet.example.com/webhook",
    "drop_pending_updates": False,
    "secret_token": "my-webhook-secret",
    "allowed_updates": ["message", "pre_checkout_query"],
    "max_connections": 80,
}, reqs[0]["body"]
assert reqs[1]["method"] == "GET"
assert reqs[1]["url"].endswith("/bot999:REAL-BOT-TOKEN/getWebhookInfo")
' "$MOCK_REQ_LOG"; then
    fail "test_restore_sends_url_secret_snapshot_and_verifies: unexpected API calls"
    return
  fi

  pass "test_restore_sends_url_secret_snapshot_and_verifies"
}

test_restore_avoids_duplicate_webhook_path() {
  setup_case "restore_dup_path"
  export MOCK_BOT_TOKEN="999:REAL-BOT-TOKEN"
  export MOCK_WEBHOOK_URL="https://cabinet.example.com/webhook"
  export MOCK_WEBHOOK_PATH="/webhook"
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {"type": "json", "status": 200, "body": {"ok": true, "result": true}},
  {"type": "json", "status": 200, "body": {"ok": true, "result": {"url": "https://cabinet.example.com/webhook"}}}
]
JSON

  if ! bash "$TARGET_SCRIPT" restore remnawave-bot-green >/dev/null 2>&1; then
    fail "test_restore_avoids_duplicate_webhook_path: exited non-zero"
    return
  fi

  if ! python3 -c '
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1])]
assert reqs[0]["body"]["url"] == "https://cabinet.example.com/webhook", reqs[0]["body"]
' "$MOCK_REQ_LOG"; then
    fail "test_restore_avoids_duplicate_webhook_path: duplicated path"
    return
  fi

  pass "test_restore_avoids_duplicate_webhook_path"
}

test_restore_omits_secret_when_unset_and_falls_back_to_snapshot_url() {
  setup_case "restore_fallback"
  export MOCK_BOT_TOKEN="999:REAL-BOT-TOKEN"
  local snap="${CASE_DIR}/snap.json"
  echo '{"url":"https://fallback.example.com/webhook"}' > "$snap"

  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {"type": "json", "status": 200, "body": {"ok": true, "result": true}},
  {"type": "json", "status": 200, "body": {"ok": true, "result": {"url": "https://fallback.example.com/webhook"}}}
]
JSON

  if ! bash "$TARGET_SCRIPT" restore remnawave-bot-green "$snap" >/dev/null 2>&1; then
    fail "test_restore_omits_secret_when_unset_and_falls_back_to_snapshot_url: exited non-zero"
    return
  fi

  if ! python3 -c '
import json, sys
reqs = [json.loads(line) for line in open(sys.argv[1])]
body = reqs[0]["body"]
assert body["url"] == "https://fallback.example.com/webhook", body
assert "secret_token" not in body, body
' "$MOCK_REQ_LOG"; then
    fail "test_restore_omits_secret_when_unset_and_falls_back_to_snapshot_url: unexpected payload"
    return
  fi

  pass "test_restore_omits_secret_when_unset_and_falls_back_to_snapshot_url"
}

test_restore_skips_polling_mode() {
  setup_case "restore_polling"
  export MOCK_BOT_RUN_MODE="polling"
  echo "[]" > "$MOCK_RESPONSES_FILE"

  local out_log="${CASE_DIR}/out.log"
  if ! bash "$TARGET_SCRIPT" restore remnawave-bot-green >"$out_log" 2>&1; then
    cat "$out_log" >&2
    fail "test_restore_skips_polling_mode: expected exit 0"
    return
  fi

  if [ -s "$MOCK_REQ_LOG" ]; then
    fail "test_restore_skips_polling_mode: expected zero API requests"
    return
  fi

  pass "test_restore_skips_polling_mode"
}

test_restore_retries_transient_error_and_fails_on_bad_response() {
  setup_case "restore_retry"
  export MOCK_BOT_TOKEN="999:RETRY-TOKEN"
  export MOCK_WEBHOOK_URL="https://cabinet.example.com"
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {"type": "http_error", "status": 503, "body": "Service Unavailable"},
  {"type": "json", "status": 200, "body": {"ok": true, "result": true}},
  {"type": "json", "status": 200, "body": {"ok": true, "result": {"url": "https://cabinet.example.com/webhook"}}}
]
JSON

  if ! bash "$TARGET_SCRIPT" restore remnawave-bot-green >/dev/null 2>&1; then
    fail "test_restore_retries_transient_error_and_fails_on_bad_response: retry on 503 failed"
    return
  fi

  # Now test failure when getWebhookInfo URL mismatches, ensuring token is NOT leaked
  rm -f "$MOCK_INDEX_FILE"
  : > "$MOCK_REQ_LOG"
  cat > "$MOCK_RESPONSES_FILE" <<'JSON'
[
  {"type": "json", "status": 200, "body": {"ok": true, "result": true}},
  {"type": "json", "status": 200, "body": {"ok": true, "result": {"url": ""}}}
]
JSON

  local err_log="${CASE_DIR}/err.log"
  if bash "$TARGET_SCRIPT" restore remnawave-bot-green >"$err_log" 2>&1; then
    fail "test_restore_retries_transient_error_and_fails_on_bad_response: expected non-zero on URL mismatch"
    return
  fi

  if grep -q "999:RETRY-TOKEN" "$err_log"; then
    fail "test_restore_retries_transient_error_and_fails_on_bad_response: token leaked in error"
    return
  fi

  pass "test_restore_retries_transient_error_and_fails_on_bad_response"
}

test_restore_fails_when_bot_token_missing() {
  setup_case "restore_no_token"
  export MOCK_WEBHOOK_URL="https://cabinet.example.com"
  echo "[]" > "$MOCK_RESPONSES_FILE"

  local err_log="${CASE_DIR}/err.log"
  if bash "$TARGET_SCRIPT" restore remnawave-bot-green >"$err_log" 2>&1; then
    fail "test_restore_fails_when_bot_token_missing: expected non-zero exit"
    return
  fi

  pass "test_restore_fails_when_bot_token_missing"
}

test_snapshot_saves_fields_with_0600_perms
test_snapshot_skips_when_container_not_running
test_snapshot_preserves_existing_file_on_empty_or_error
test_restore_sends_url_secret_snapshot_and_verifies
test_restore_avoids_duplicate_webhook_path
test_restore_omits_secret_when_unset_and_falls_back_to_snapshot_url
test_restore_skips_polling_mode
test_restore_retries_transient_error_and_fails_on_bad_response
test_restore_fails_when_bot_token_missing

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[ "$FAIL_COUNT" -eq 0 ]
