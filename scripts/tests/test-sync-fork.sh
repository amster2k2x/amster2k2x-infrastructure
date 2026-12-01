#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SYNC_SCRIPT="${REPO_ROOT}/.github/actions/sync-fork/sync.sh"
ACTION_YML="${REPO_ROOT}/.github/actions/sync-fork/action.yml"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test-sync-fork.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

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

# Helper to create a fresh pair of bare repos (upstream & target) with an initial commit on main.
# Sets UPSTREAM_BARE, TARGET_BARE, REMOTES_DIR, SCRATCH_DIR for the given test name.
setup_repos() {
  local test_name="$1"
  local base_dir="${TMP_DIR}/${test_name}"
  REMOTES_DIR="${base_dir}/remotes"
  UPSTREAM_BARE="${REMOTES_DIR}/org/upstream-repo.git"
  TARGET_BARE="${REMOTES_DIR}/myorg/target-repo.git"
  SCRATCH_DIR="${base_dir}/scratch"

  mkdir -p "$UPSTREAM_BARE" "$TARGET_BARE" "$SCRATCH_DIR"
  git init --bare -q "$UPSTREAM_BARE"
  git -C "$UPSTREAM_BARE" symbolic-ref HEAD refs/heads/main
  git init --bare -q "$TARGET_BARE"
  git -C "$TARGET_BARE" symbolic-ref HEAD refs/heads/main

  local init_clone="${SCRATCH_DIR}/init"
  git clone -q "$UPSTREAM_BARE" "$init_clone"
  git -C "$init_clone" checkout -q -b main
  git -C "$init_clone" config user.name "Test User"
  git -C "$init_clone" config user.email "test@example.com"
  echo "initial" > "${init_clone}/README.md"
  git -C "$init_clone" add README.md
  git -C "$init_clone" commit -q -m "initial commit"
  git -C "$init_clone" push -q origin main
  git -C "$init_clone" push -q "$TARGET_BARE" main
}

run_sync() {
  local output_file="$1"
  local log_file="$2"
  local token="${3:-}"

  : > "$output_file"
  UPSTREAM_REPO="org/upstream-repo" \
  TARGET_REPO="myorg/target-repo" \
  UPSTREAM_BRANCH="main" \
  TARGET_BRANCH="main" \
  SYNC_TOKEN="$token" \
  GIT_BASE_URL="file://${REMOTES_DIR}" \
  GITHUB_OUTPUT="$output_file" \
  RUNNER_TEMP="${TMP_DIR}" \
    bash "$SYNC_SCRIPT" >"$log_file" 2>&1
}

test_up_to_date() {
  setup_repos "up_to_date"
  local before_head after_head output_file log_file
  before_head="$(git -C "$TARGET_BARE" rev-parse refs/heads/main)"
  output_file="${TMP_DIR}/up_to_date/github_output"
  log_file="${TMP_DIR}/up_to_date/sync.log"

  if ! run_sync "$output_file" "$log_file"; then
    cat "$log_file" >&2
    fail "test_up_to_date: sync.sh exited non-zero"
    return
  fi

  after_head="$(git -C "$TARGET_BARE" rev-parse refs/heads/main)"
  if [[ "$before_head" != "$after_head" ]]; then
    fail "test_up_to_date: target remote HEAD changed ($before_head -> $after_head)"
    return
  fi

  if ! grep -qx "has_new_commits=false" "$output_file"; then
    fail "test_up_to_date: expected has_new_commits=false, got: $(cat "$output_file")"
    return
  fi

  pass "test_up_to_date"
}

test_fast_forward() {
  setup_repos "fast_forward"
  local up_clone="${SCRATCH_DIR}/upstream"
  git clone -q "$UPSTREAM_BARE" "$up_clone"
  git -C "$up_clone" config user.name "Upstream"
  git -C "$up_clone" config user.email "upstream@example.com"
  echo "new feature" > "${up_clone}/feature.txt"
  git -C "$up_clone" add feature.txt
  git -C "$up_clone" commit -q -m "upstream feature"
  git -C "$up_clone" push -q origin main

  local upstream_head target_head output_file log_file
  upstream_head="$(git -C "$UPSTREAM_BARE" rev-parse refs/heads/main)"
  output_file="${TMP_DIR}/fast_forward/github_output"
  log_file="${TMP_DIR}/fast_forward/sync.log"

  if ! run_sync "$output_file" "$log_file"; then
    cat "$log_file" >&2
    fail "test_fast_forward: sync.sh exited non-zero"
    return
  fi

  target_head="$(git -C "$TARGET_BARE" rev-parse refs/heads/main)"
  if [[ "$target_head" != "$upstream_head" ]]; then
    fail "test_fast_forward: target HEAD ($target_head) != upstream HEAD ($upstream_head)"
    return
  fi

  if ! grep -qx "has_new_commits=true" "$output_file"; then
    fail "test_fast_forward: expected has_new_commits=true, got: $(cat "$output_file")"
    return
  fi

  pass "test_fast_forward"
}

test_diverged_merge() {
  setup_repos "diverged_merge"

  # Target adds .github/workflows/ci-cd.yml
  local tgt_clone="${SCRATCH_DIR}/target"
  git clone -q "$TARGET_BARE" "$tgt_clone"
  git -C "$tgt_clone" config user.name "Target"
  git -C "$tgt_clone" config user.email "target@example.com"
  mkdir -p "${tgt_clone}/.github/workflows"
  echo "name: CI" > "${tgt_clone}/.github/workflows/ci-cd.yml"
  git -C "$tgt_clone" add .github/workflows/ci-cd.yml
  git -C "$tgt_clone" commit -q -m "add workflow"
  git -C "$tgt_clone" push -q origin main

  # Upstream adds app.txt
  local up_clone="${SCRATCH_DIR}/upstream"
  git clone -q "$UPSTREAM_BARE" "$up_clone"
  git -C "$up_clone" config user.name "Upstream"
  git -C "$up_clone" config user.email "upstream@example.com"
  echo "app v2" > "${up_clone}/app.txt"
  git -C "$up_clone" add app.txt
  git -C "$up_clone" commit -q -m "add app.txt"
  git -C "$up_clone" push -q origin main

  local output_file log_file
  output_file="${TMP_DIR}/diverged_merge/github_output"
  log_file="${TMP_DIR}/diverged_merge/sync.log"

  if ! run_sync "$output_file" "$log_file"; then
    cat "$log_file" >&2
    fail "test_diverged_merge: sync.sh exited non-zero"
    return
  fi

  if ! grep -qx "has_new_commits=true" "$output_file"; then
    fail "test_diverged_merge: expected has_new_commits=true, got: $(cat "$output_file")"
    return
  fi

  local verify_clone="${SCRATCH_DIR}/verify"
  git clone -q "$TARGET_BARE" "$verify_clone"
  if [[ ! -f "${verify_clone}/.github/workflows/ci-cd.yml" || ! -f "${verify_clone}/app.txt" ]]; then
    fail "test_diverged_merge: target remote missing expected merged files"
    return
  fi

  pass "test_diverged_merge"
}

test_merge_conflict() {
  setup_repos "merge_conflict"

  # Target adds/modifies conflict.txt
  local tgt_clone="${SCRATCH_DIR}/target"
  git clone -q "$TARGET_BARE" "$tgt_clone"
  git -C "$tgt_clone" config user.name "Target"
  git -C "$tgt_clone" config user.email "target@example.com"
  echo "target change" > "${tgt_clone}/conflict.txt"
  git -C "$tgt_clone" add conflict.txt
  git -C "$tgt_clone" commit -q -m "target conflict"
  git -C "$tgt_clone" push -q origin main

  # Upstream adds/modifies conflict.txt differently
  local up_clone="${SCRATCH_DIR}/upstream"
  git clone -q "$UPSTREAM_BARE" "$up_clone"
  git -C "$up_clone" config user.name "Upstream"
  git -C "$up_clone" config user.email "upstream@example.com"
  echo "upstream change" > "${up_clone}/conflict.txt"
  git -C "$up_clone" add conflict.txt
  git -C "$up_clone" commit -q -m "upstream conflict"
  git -C "$up_clone" push -q origin main

  local before_head after_head output_file log_file
  before_head="$(git -C "$TARGET_BARE" rev-parse refs/heads/main)"
  output_file="${TMP_DIR}/merge_conflict/github_output"
  log_file="${TMP_DIR}/merge_conflict/sync.log"

  if run_sync "$output_file" "$log_file"; then
    fail "test_merge_conflict: expected non-zero exit on merge conflict"
    return
  fi

  if ! grep -qi "CONFLICT" "$log_file"; then
    cat "$log_file" >&2
    fail "test_merge_conflict: expected CONFLICT in git output"
    return
  fi

  after_head="$(git -C "$TARGET_BARE" rev-parse refs/heads/main)"
  if [[ "$before_head" != "$after_head" ]]; then
    fail "test_merge_conflict: target remote HEAD changed despite conflict"
    return
  fi

  pass "test_merge_conflict"
}

test_token_hygiene() {
  setup_repos "token_hygiene"
  local up_clone="${SCRATCH_DIR}/upstream"
  git clone -q "$UPSTREAM_BARE" "$up_clone"
  git -C "$up_clone" config user.name "Upstream"
  git -C "$up_clone" config user.email "upstream@example.com"
  echo "hygiene" > "${up_clone}/hygiene.txt"
  git -C "$up_clone" add hygiene.txt
  git -C "$up_clone" commit -q -m "hygiene commit"
  git -C "$up_clone" push -q origin main

  local secret="super-secret-pat-value"
  local output_file log_file
  output_file="${TMP_DIR}/token_hygiene/github_output"
  log_file="${TMP_DIR}/token_hygiene/sync.log"

  if ! run_sync "$output_file" "$log_file" "$secret"; then
    cat "$log_file" >&2
    fail "test_token_hygiene: sync.sh exited non-zero"
    return
  fi

  if grep -qF "$secret" "$log_file"; then
    fail "test_token_hygiene: SYNC_TOKEN leaked in stdout/stderr"
    return
  fi

  if ! grep -q "http.extraheader=AUTHORIZATION: basic" "$SYNC_SCRIPT"; then
    fail "test_token_hygiene: sync.sh does not use http.extraheader"
    return
  fi

  if grep -E '\$\{?SYNC_TOKEN\}?@|x-access-token:\$\{?SYNC_TOKEN\}?@' "$SYNC_SCRIPT" >/dev/null; then
    fail "test_token_hygiene: sync.sh embeds SYNC_TOKEN in URL"
    return
  fi

  pass "test_token_hygiene"
}

test_action_yml_valid() {
  if [[ ! -f "$ACTION_YML" ]]; then
    fail "test_action_yml_valid: missing $ACTION_YML"
    return
  fi

  if ! ruby -ryaml -e '
    data = YAML.load_file(ARGV[0])
    raise "runs.using != composite" unless data.dig("runs", "using") == "composite"
    inputs = data["inputs"] || {}
    %w[upstream_repo target_repo token].each do |req|
      raise "missing required input #{req}" unless inputs.dig(req, "required") == true
    end
    %w[upstream_branch target_branch].each do |opt|
      raise "missing default main for #{opt}" unless inputs.dig(opt, "default") == "main"
    end
    outputs = data["outputs"] || {}
    raise "missing output has_new_commits" unless outputs.key?("has_new_commits")
  ' "$ACTION_YML"; then
    fail "test_action_yml_valid: action.yml validation failed"
    return
  fi

  pass "test_action_yml_valid"
}

test_disables_auto_gc_and_maintenance() {
  if ! grep -q -- '-c gc\.auto=0' "$SYNC_SCRIPT" || ! grep -q -- '-c maintenance\.auto=false' "$SYNC_SCRIPT"; then
    fail "test_disables_auto_gc_and_maintenance: run_git must pass -c gc.auto=0 and -c maintenance.auto=false"
    return
  fi

  if ! grep -q 'git config gc\.auto 0' "$SYNC_SCRIPT" || ! grep -q 'git config maintenance\.auto false' "$SYNC_SCRIPT"; then
    fail "test_disables_auto_gc_and_maintenance: sync.sh must set local git config gc.auto 0 and maintenance.auto false"
    return
  fi

  pass "test_disables_auto_gc_and_maintenance"
}

test_cleanup_resilient_to_rm_race() {
  setup_repos "cleanup_race"
  local shim_bin="${TMP_DIR}/cleanup_race/bin"
  mkdir -p "$shim_bin"
  cat > "${shim_bin}/rm" <<'RMEOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == *sync-fork.* ]]; then
    echo "rm: cannot remove '${arg}/repo': Directory not empty" >&2
    exit 1
  fi
done
exec /bin/rm "$@"
RMEOF
  chmod +x "${shim_bin}/rm"

  local output_file="${TMP_DIR}/cleanup_race/github_output"
  local log_file="${TMP_DIR}/cleanup_race/sync.log"
  if ! PATH="${shim_bin}:${PATH}" run_sync "$output_file" "$log_file"; then
    cat "$log_file" >&2
    /bin/rm -rf "${TMP_DIR}/sync-fork."* 2>/dev/null || true
    fail "test_cleanup_resilient_to_rm_race: sync.sh failed when rm -rf hit Directory not empty"
    return
  fi

  if ! grep -qx "has_new_commits=false" "$output_file"; then
    /bin/rm -rf "${TMP_DIR}/sync-fork."* 2>/dev/null || true
    fail "test_cleanup_resilient_to_rm_race: expected has_new_commits=false, got: $(cat "$output_file")"
    return
  fi

  # Also verify real failure exit codes (e.g. merge conflict) are preserved when cleanup fails
  setup_repos "cleanup_race_conflict"
  local up_clone="${SCRATCH_DIR}/upstream"
  local tgt_clone="${SCRATCH_DIR}/target"
  git clone -q "$UPSTREAM_BARE" "$up_clone"
  git -C "$up_clone" config user.name "Upstream"
  git -C "$up_clone" config user.email "upstream@example.com"
  echo "upstream-line" > "${up_clone}/conflict.txt"
  git -C "$up_clone" add conflict.txt
  git -C "$up_clone" commit -q -m "upstream conflict"
  git -C "$up_clone" push -q origin main

  git clone -q "$TARGET_BARE" "$tgt_clone"
  git -C "$tgt_clone" config user.name "Target"
  git -C "$tgt_clone" config user.email "target@example.com"
  echo "target-line" > "${tgt_clone}/conflict.txt"
  git -C "$tgt_clone" add conflict.txt
  git -C "$tgt_clone" commit -q -m "target conflict"
  git -C "$tgt_clone" push -q origin main

  local conflict_out="${TMP_DIR}/cleanup_race_conflict/github_output"
  local conflict_log="${TMP_DIR}/cleanup_race_conflict/sync.log"
  if PATH="${shim_bin}:${PATH}" run_sync "$conflict_out" "$conflict_log"; then
    /bin/rm -rf "${TMP_DIR}/sync-fork."* 2>/dev/null || true
    fail "test_cleanup_resilient_to_rm_race: expected non-zero exit on merge conflict"
    return
  fi

  /bin/rm -rf "${TMP_DIR}/sync-fork."* 2>/dev/null || true
  pass "test_cleanup_resilient_to_rm_race"
}

test_up_to_date
test_fast_forward
test_diverged_merge
test_merge_conflict
test_token_hygiene
test_action_yml_valid
test_disables_auto_gc_and_maintenance
test_cleanup_resilient_to_rm_race

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[[ "$FAIL_COUNT" -eq 0 ]]
