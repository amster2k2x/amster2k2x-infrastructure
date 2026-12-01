#!/usr/bin/env bash
set -euo pipefail

: "${UPSTREAM_REPO:?UPSTREAM_REPO is required}"
: "${TARGET_REPO:?TARGET_REPO is required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
TARGET_BRANCH="${TARGET_BRANCH:-main}"
GIT_BASE_URL="${GIT_BASE_URL:-https://github.com}"
SYNC_TOKEN="${SYNC_TOKEN:-}"

run_git() {
  if [[ -n "$SYNC_TOKEN" && "$GIT_BASE_URL" == http* ]]; then
    local basic_auth
    basic_auth="$(printf 'x-access-token:%s' "$SYNC_TOKEN" | base64 | tr -d '\n')"
    git -c gc.auto=0 -c maintenance.auto=false -c "http.extraheader=AUTHORIZATION: basic ${basic_auth}" "$@"
  else
    git -c gc.auto=0 -c maintenance.auto=false "$@"
  fi
}

WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/sync-fork.XXXXXX")"
cleanup() {
  local rc=$?
  cd / || true
  rm -rf "$WORK_DIR" 2>/dev/null || true
  exit "$rc"
}
trap cleanup EXIT

run_git clone --branch "$TARGET_BRANCH" --single-branch "${GIT_BASE_URL}/${TARGET_REPO}.git" "${WORK_DIR}/repo"
cd "${WORK_DIR}/repo"

git config gc.auto 0
git config maintenance.auto false
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git remote add upstream "${GIT_BASE_URL}/${UPSTREAM_REPO}.git"
run_git fetch upstream "$UPSTREAM_BRANCH"

BEFORE="$(git rev-parse HEAD)"
git merge --no-edit "upstream/${UPSTREAM_BRANCH}"
AFTER="$(git rev-parse HEAD)"

if [[ "$BEFORE" != "$AFTER" ]]; then
  run_git push origin "$TARGET_BRANCH"
  echo "has_new_commits=true" >> "$GITHUB_OUTPUT"
else
  echo "has_new_commits=false" >> "$GITHUB_OUTPUT"
fi
