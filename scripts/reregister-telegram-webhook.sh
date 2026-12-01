#!/usr/bin/env bash
set -euo pipefail

DOCKER_BIN="${DOCKER_BIN:-docker}"
PYTHON_BIN="${PYTHON_BIN:-python}"
TELEGRAM_API_BASE="${TELEGRAM_API_BASE:-https://api.telegram.org}"
TG_RETRY_DELAY="${TG_RETRY_DELAY:-2}"
TG_MAX_ATTEMPTS="${TG_MAX_ATTEMPTS:-3}"

usage() {
  echo "Usage: $0 {snapshot <container> <snapshot_file>|restore <container> [snapshot_file]}" >&2
  exit 2
}

cmd_snapshot() {
  local container="${1:-}"
  local snapshot_file="${2:-}"
  [ -n "$container" ] && [ -n "$snapshot_file" ] || usage

  local running
  running="$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$container" 2>/dev/null || echo false)"
  if [ "$running" != "true" ]; then
    echo "ℹ️ Container $container is not running — skipping webhook snapshot"
    exit 0
  fi

  local payload
  payload="$("$DOCKER_BIN" exec -i \
    -e "TELEGRAM_API_BASE=$TELEGRAM_API_BASE" \
    "$container" "$PYTHON_BIN" - <<'PYEOF'
import json
import os
import sys
import urllib.error
import urllib.request

if os.environ.get("BOT_RUN_MODE", "").strip().lower() == "polling":
    sys.exit(0)

token = (os.environ.get("BOT_TOKEN") or os.environ.get("TELEGRAM_BOT_TOKEN") or "").strip()
if not token:
    sys.stderr.write("Warning: BOT_TOKEN is not set in container; skipping webhook snapshot\n")
    sys.exit(0)

api_base = os.environ.get("TELEGRAM_API_BASE", "https://api.telegram.org").rstrip("/")
req = urllib.request.Request(f"{api_base}/bot{token}/getWebhookInfo", method="GET")

try:
    with urllib.request.urlopen(req, timeout=15) as resp:
        data = json.loads(resp.read().decode("utf-8"))
except urllib.error.HTTPError as exc:
    sys.stderr.write(f"Warning: getWebhookInfo HTTP {exc.code}; skipping snapshot\n")
    sys.exit(0)
except urllib.error.URLError as exc:
    sys.stderr.write(f"Warning: getWebhookInfo network error ({type(exc).__name__}); skipping snapshot\n")
    sys.exit(0)
except Exception as exc:
    sys.stderr.write(f"Warning: getWebhookInfo failed ({type(exc).__name__}); skipping snapshot\n")
    sys.exit(0)

if not data.get("ok"):
    sys.exit(0)

result = data.get("result") or {}
url = (result.get("url") or "").strip()
allowed = result.get("allowed_updates")
max_conn = result.get("max_connections")

has_url = url.startswith("https://")
has_allowed = isinstance(allowed, list) and len(allowed) > 0
if not has_url and not has_allowed:
    sys.exit(0)

out = {"url": url}
if has_allowed:
    out["allowed_updates"] = allowed
if isinstance(max_conn, int) and max_conn > 0:
    out["max_connections"] = max_conn

print(json.dumps(out, separators=(",", ":")))
PYEOF
  )" || true

  if [ -z "$payload" ]; then
    exit 0
  fi

  local snap_dir tmp_file
  snap_dir="$(dirname "$snapshot_file")"
  mkdir -p "$snap_dir"
  tmp_file="$(
    umask 077
    mktemp "${snap_dir}/.tg-webhook-snap.XXXXXX"
  )"
  (
    umask 077
    printf '%s\n' "$payload" > "$tmp_file"
  )
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$snapshot_file"
  echo "📸 Saved Telegram webhook snapshot to $snapshot_file"
}

cmd_restore() {
  local container="${1:-}"
  local snapshot_file="${2:-}"
  [ -n "$container" ] || usage

  local snapshot_json="{}"
  if [ -n "$snapshot_file" ]; then
    CLEANUP_SNAPSHOT="$snapshot_file"
    trap 'if [ -n "${CLEANUP_SNAPSHOT:-}" ]; then rm -f "$CLEANUP_SNAPSHOT"; fi' EXIT
    if [ -r "$snapshot_file" ]; then
      snapshot_json="$(cat "$snapshot_file")"
      [ -n "$snapshot_json" ] || snapshot_json="{}"
    fi
  fi

  "$DOCKER_BIN" exec -i \
    -e "SNAPSHOT_JSON=$snapshot_json" \
    -e "TELEGRAM_API_BASE=$TELEGRAM_API_BASE" \
    -e "TG_RETRY_DELAY=$TG_RETRY_DELAY" \
    -e "TG_MAX_ATTEMPTS=$TG_MAX_ATTEMPTS" \
    "$container" "$PYTHON_BIN" - <<'PYEOF'
import json
import os
import sys
import time
import urllib.error
import urllib.request

if os.environ.get("BOT_RUN_MODE", "").strip().lower() == "polling":
    print("Skipping Telegram webhook registration (BOT_RUN_MODE=polling)")
    sys.exit(0)

token = (os.environ.get("BOT_TOKEN") or os.environ.get("TELEGRAM_BOT_TOKEN") or "").strip()
if not token:
    sys.stderr.write("ERROR: BOT_TOKEN (or TELEGRAM_BOT_TOKEN) is not set in container\n")
    sys.exit(1)

try:
    snapshot = json.loads(os.environ.get("SNAPSHOT_JSON", "{}") or "{}")
    if not isinstance(snapshot, dict):
        snapshot = {}
except Exception:
    snapshot = {}

webhook_url = os.environ.get("WEBHOOK_URL", "").strip().rstrip("/")
webhook_path = os.environ.get("WEBHOOK_PATH", "/webhook").strip() or "/webhook"
webhook_path = "/" + webhook_path.lstrip("/")

if webhook_url:
    if webhook_url.endswith(webhook_path):
        target_url = webhook_url
    else:
        target_url = webhook_url + webhook_path
else:
    target_url = (snapshot.get("url") or "").strip()

if not target_url.startswith("https://"):
    sys.stderr.write("ERROR: Webhook target URL must start with https:// (got invalid or empty URL)\n")
    sys.exit(1)

payload = {
    "url": target_url,
    "drop_pending_updates": False,
}
secret = os.environ.get("WEBHOOK_SECRET_TOKEN", "").strip()
if secret:
    payload["secret_token"] = secret

allowed = snapshot.get("allowed_updates")
if isinstance(allowed, list) and len(allowed) > 0:
    payload["allowed_updates"] = allowed

max_conn = snapshot.get("max_connections")
if isinstance(max_conn, int) and max_conn > 0:
    payload["max_connections"] = max_conn

api_base = os.environ.get("TELEGRAM_API_BASE", "https://api.telegram.org").rstrip("/")
retry_delay = float(os.environ.get("TG_RETRY_DELAY", "2"))
max_attempts = max(1, int(os.environ.get("TG_MAX_ATTEMPTS", "3")))


def call_telegram(method_name, body_dict=None):
    url = f"{api_base}/bot{token}/{method_name}"
    data_bytes = None
    headers = {}
    method = "GET"
    if body_dict is not None:
        method = "POST"
        data_bytes = json.dumps(body_dict).encode("utf-8")
        headers["Content-Type"] = "application/json"

    for attempt in range(1, max_attempts + 1):
        req = urllib.request.Request(url, data=data_bytes, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            err_body = ""
            try:
                err_body = exc.read().decode("utf-8", errors="replace")
            except Exception:
                pass
            if exc.code in (429, 500, 502, 503, 504) and attempt < max_attempts:
                time.sleep(retry_delay)
                continue
            try:
                parsed = json.loads(err_body)
                code = parsed.get("error_code", exc.code)
                desc = parsed.get("description", "HTTP error")
                sys.stderr.write(f"ERROR: Telegram {method_name} failed: {code} {desc}\n")
            except Exception:
                sys.stderr.write(f"ERROR: Telegram {method_name} failed with HTTP {exc.code}\n")
            sys.exit(1)
        except urllib.error.URLError as exc:
            if attempt < max_attempts:
                time.sleep(retry_delay)
                continue
            sys.stderr.write(f"ERROR: Telegram {method_name} network error ({type(exc).__name__})\n")
            sys.exit(1)
        except Exception as exc:
            sys.stderr.write(f"ERROR: Telegram {method_name} unexpected error ({type(exc).__name__})\n")
            sys.exit(1)


set_resp = call_telegram("setWebhook", payload)
if not set_resp.get("ok"):
    code = set_resp.get("error_code", "unknown")
    desc = set_resp.get("description", "unknown error")
    sys.stderr.write(f"ERROR: Telegram setWebhook returned ok=false: {code} {desc}\n")
    sys.exit(1)

info_resp = call_telegram("getWebhookInfo")
actual_url = ((info_resp.get("result") or {}).get("url") or "").strip() if info_resp.get("ok") else ""
if not info_resp.get("ok") or actual_url != target_url:
    sys.stderr.write(f"ERROR: Webhook verification failed (expected={target_url}, actual={actual_url})\n")
    sys.exit(1)

print(f"✅ Telegram webhook registered and verified: {target_url} (secret_token={'set' if secret else 'unset'})")
PYEOF
}

subcmd="${1:-}"
shift || true

case "$subcmd" in
  snapshot)
    cmd_snapshot "$@"
    ;;
  restore)
    cmd_restore "$@"
    ;;
  *)
    usage
    ;;
esac
