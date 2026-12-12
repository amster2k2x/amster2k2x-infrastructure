#!/usr/bin/env bash
set -euo pipefail

NGINX_CONFIG="${NGINX_CONFIG:?}"
SERVICE="${SERVICE:?}"
TARGET_SLOT="${TARGET_SLOT:?}"          # blue | green
CONTAINER_PORT="${CONTAINER_PORT:-3000}" # port inside the container (always 3000 for panel)
NGINX_CONTAINER="${NGINX_CONTAINER:-nginx}"
DOCKER_BIN="${DOCKER_BIN:-docker}"

if [ "$TARGET_SLOT" != "blue" ] && [ "$TARGET_SLOT" != "green" ]; then
  echo "❌ Invalid TARGET_SLOT: '$TARGET_SLOT' (expected 'blue' or 'green')" >&2
  exit 1
fi

PREV_SLOT=$([ "$TARGET_SLOT" = "blue" ] && echo "green" || echo "blue")
ACTIVE_CONTAINER="${SERVICE}-${TARGET_SLOT}"
INACTIVE_CONTAINER="${SERVICE}-${PREV_SLOT}"

echo "🔀 Switching upstream: ${INACTIVE_CONTAINER} → ${ACTIVE_CONTAINER}:${CONTAINER_PORT}"

cp "$NGINX_CONFIG" "${NGINX_CONFIG}.bak"

# Write to a temp file, then cat it back into the ORIGINAL file (not sed -i).
# sed -i does a write-and-rename under the hood, which swaps in a new inode —
# that breaks Docker's single-file bind mount, since the running nginx
# container stays attached to the old (now-orphaned) inode and silently
# never sees the change. `cat > file` truncates and writes into the
# existing inode instead, which the bind mount actually tracks.
sed -E \
  "s#server[[:space:]]+${SERVICE}-(blue|green):${CONTAINER_PORT};#server ${ACTIVE_CONTAINER}:${CONTAINER_PORT};#g" \
  "$NGINX_CONFIG" > "${NGINX_CONFIG}.tmp"

if cmp -s "$NGINX_CONFIG" "${NGINX_CONFIG}.tmp" \
  || ! grep -qE "server[[:space:]]+${ACTIVE_CONTAINER}:${CONTAINER_PORT};" "${NGINX_CONFIG}.tmp" \
  || grep -qE "server[[:space:]]+${INACTIVE_CONTAINER}:${CONTAINER_PORT};" "${NGINX_CONFIG}.tmp"; then
  echo "❌ Failed to update upstream for ${SERVICE} to ${ACTIVE_CONTAINER}:${CONTAINER_PORT} in ${NGINX_CONFIG}" >&2
  rm -f "${NGINX_CONFIG}.tmp"
  exit 1
fi

cat "${NGINX_CONFIG}.tmp" > "$NGINX_CONFIG"
rm -f "${NGINX_CONFIG}.tmp"

if ! "$DOCKER_BIN" exec "$NGINX_CONTAINER" nginx -t 2>/dev/null; then
  echo "❌ nginx -t failed — restoring backup" >&2
  cat "${NGINX_CONFIG}.bak" > "$NGINX_CONFIG"
  exit 1
fi

if ! "$DOCKER_BIN" exec "$NGINX_CONTAINER" nginx -s reload; then
  echo "❌ nginx -s reload failed — restoring backup" >&2
  cat "${NGINX_CONFIG}.bak" > "$NGINX_CONFIG"
  exit 1
fi
echo "✅ nginx reloaded — traffic now on ${ACTIVE_CONTAINER}:${CONTAINER_PORT}"