# Split Upstream Sync Workflows Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the monolithic `.github/workflows/upstream-sync.yml` with 4 independent upstream sync workflows backed by a shared local composite action `.github/actions/sync-fork` and concurrency protection on `deploy-test.yml`.

**Architecture:** A local composite action (`.github/actions/sync-fork/action.yml` + `sync.sh`) handles fork syncing inside a temporary directory via pure `git` so `$GITHUB_WORKSPACE` is never wiped mid-run. Two workflows (`upstream-sync-bot.yml` on Friday 23:00 UTC+3 and `upstream-sync-panel.yml` on Saturday 08:05 UTC+3) run `sync → build → deploy-test → deploy-prod-*` and share a repository-wide `aws-test-env` concurrency lock defined in `deploy-test.yml`. Two lighter workflows (`upstream-sync-sub.yml` and `upstream-sync-node.yml`) run on Saturday morning and skip `deploy-test.yml`, promoting straight to `deploy-prod-*` (gated by `environment: prod`).

**Architecture Diagram:**

```mermaid
flowchart LR
  ACT[".github/actions/sync-fork (sync.sh)"]

  subgraph bot["upstream-sync-bot.yml (Fri 20:00 UTC)"]
    B1["sync-bot + sync-cabinet"] --> B2["build-bot + build-cabinet"] --> B3["deploy-test (aws-test-env lock)"] --> B4["deploy-prod-bot"]
  end
  subgraph panel["upstream-sync-panel.yml (Sat 05:05 UTC)"]
    P1["sync-frontend + sync-backend"] --> P2["build-frontend"] --> P3["build-backend"] --> P4["deploy-test (aws-test-env lock)"] --> P5["deploy-prod-panel"]
  end
  subgraph sub["upstream-sync-sub.yml (Sat 05:15 UTC)"]
    S1["sync-subscription-page"] --> S2["build-subscription-page"] --> S3["deploy-prod-sub"]
  end
  subgraph node["upstream-sync-node.yml (Sat 05:25 UTC)"]
    N1["sync-remnawave-node"] --> N2["build-remnawave-node"] --> N3["deploy-prod-nodes"]
  end

  ACT -.-> B1
  ACT -.-> P1
  ACT -.-> S1
  ACT -.-> N1
```

**Tech Stack:** GitHub Actions YAML, Bash + Git, Ruby stdlib `yaml` (workflow validation tests).

**Spec:** [2026-11-30-split-upstream-sync-design.md](file:///Users/sam/Documents/IT/Dev/amster2k2x/infrastructure/amster2k2x-infrastructure/docs/superpowers/specs/2026-11-30-split-upstream-sync-design.md)

## Global Constraints

- Pin `actions/checkout` to exact existing SHA `3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1` with `persist-credentials: false`.
- Do NOT modify Terraform, Ansible, `build-and-push-*.yml`, or `deploy-prod-*.yml`.
- Do NOT stage or touch unrelated pre-existing modified/untracked files in the working tree (`docker/`, `nginx/`, `.vscode/`, `ansible/`, `terraform/`).
- Every `concurrency:` block MUST set `cancel-in-progress: false`.
- `aws-test-env` concurrency group MUST live ONLY on `deploy-test.yml` (top-level), never on caller workflows (prevents caller/callee deadlock). Each upstream workflow uses `group: ${{ github.workflow }}`.
- `deploy-test.yml` calls from upstream workflows MUST pass `auto_destroy: false`.

## Review Focus

1. **Diverged fork with local commits:** Fork has a local commit (e.g., `.github/workflows/ci-cd.yml`) while upstream advances on another file → `sync.sh` creates a clean merge commit (`--no-edit`), pushes to target, and outputs `has_new_commits=true`.
2. **Already up-to-date fork (or fork ahead of upstream):** No new upstream commits → `sync.sh` exits 0, outputs `has_new_commits=false`, and does not push.
3. **Merge conflict on upstream sync:** Conflicting edits on the same line → `sync.sh` exits non-zero and leaves target remote untouched.
4. **Token hygiene:** `SYNC_TOKEN` passed into `sync.sh` never appears in `.git/config`, remote URLs, or command stdout/stderr.
5. **Panel frontend-only change & frontend failure handling:** In `upstream-sync-panel.yml`, `build-remnawave-backend` MUST depend on both `sync-remnawave-backend` and `build-remnawave-frontend`, run when only frontend changed or `workflow_dispatch` picked `remnawave-frontend`, and NOT run if `build-remnawave-frontend` failed.

---

### Task 1: Local Composite Action `.github/actions/sync-fork`

**Files:**
- Create: `.github/actions/sync-fork/sync.sh`
- Create: `.github/actions/sync-fork/action.yml`
- Test: `scripts/tests/test-sync-fork.sh`

**Interfaces:**
- Produces:
  - Composite action `.github/actions/sync-fork` with inputs `upstream_repo` (required), `target_repo` (required), `token` (required), `upstream_branch` (default `'main'`), `target_branch` (default `'main'`), and output `has_new_commits` (`'true'` or `'false'`).
  - Executable script `.github/actions/sync-fork/sync.sh` accepting env vars `UPSTREAM_REPO`, `TARGET_REPO`, `UPSTREAM_BRANCH` (default `main`), `TARGET_BRANCH` (default `main`), `SYNC_TOKEN`, `GIT_BASE_URL` (default `https://github.com`), `GITHUB_OUTPUT`, and optional `RUNNER_TEMP`.

- [ ] **Step 1: Write the failing test `scripts/tests/test-sync-fork.sh`**

Create an executable bash test script covering all 4 `sync.sh` Review Focus cases using isolated local bare git repos in a temp directory (`GIT_BASE_URL="file://${TMP_DIR}/remotes"`):
- `test_up_to_date`: target matches upstream → exit 0, `has_new_commits=false`, remote HEAD unchanged.
- `test_fast_forward`: upstream adds a commit → exit 0, `has_new_commits=true`, target remote matches upstream HEAD.
- `test_diverged_merge`: target adds `.github/workflows/ci-cd.yml`, upstream adds `app.txt` → exit 0, `has_new_commits=true`, target remote contains both files.
- `test_merge_conflict`: both target and upstream modify `conflict.txt` differently → exit non-zero, target remote HEAD unchanged.
- `test_token_hygiene`: run with `SYNC_TOKEN="super-secret-pat-value"` (assert stdout+stderr never contain `super-secret-pat-value`, and verify `sync.sh` uses `http.extraheader` rather than embedding `SYNC_TOKEN` in any remote URL).
- `test_action_yml_valid`: validate `.github/actions/sync-fork/action.yml` with `ruby -ryaml` checking `runs.using == 'composite'`, required inputs (`upstream_repo`, `target_repo`, `token`), optional branch defaults (`main`), and output `has_new_commits`.

- [ ] **Step 2: Run test to verify it fails**

Run: `bash scripts/tests/test-sync-fork.sh`
Expected: FAIL (`.github/actions/sync-fork/sync.sh` and `action.yml` do not exist yet).

- [ ] **Step 3: Implement `.github/actions/sync-fork/sync.sh` and `.github/actions/sync-fork/action.yml`**

In `.github/actions/sync-fork/sync.sh` (`chmod +x`):
- `set -euo pipefail`.
- Validate required env vars (`UPSTREAM_REPO`, `TARGET_REPO`, `GITHUB_OUTPUT`). Default `UPSTREAM_BRANCH=main`, `TARGET_BRANCH=main`, `GIT_BASE_URL=https://github.com`.
- Define `run_git()` helper: when `SYNC_TOKEN` is non-empty and `GIT_BASE_URL` starts with `http`, compute `BASIC_AUTH=$(printf 'x-access-token:%s' "$SYNC_TOKEN" | base64 | tr -d '\n')` and invoke `git -c "http.extraheader=AUTHORIZATION: basic ${BASIC_AUTH}" "$@"`; otherwise invoke `git "$@"`.
- Create temp workspace `WORK_DIR=$(mktemp -d "${RUNNER_TEMP:-/tmp}/sync-fork.XXXXXX")` with `trap 'rm -rf "$WORK_DIR"' EXIT`.
- `run_git clone --branch "$TARGET_BRANCH" --single-branch "${GIT_BASE_URL}/${TARGET_REPO}.git" "$WORK_DIR/repo"`, `cd "$WORK_DIR/repo"`.
- Configure `user.name` (`github-actions[bot]`) and `user.email` (`41898282+github-actions[bot]@users.noreply.github.com`).
- Add `upstream` remote (`${GIT_BASE_URL}/${UPSTREAM_REPO}.git`) and `run_git fetch upstream "$UPSTREAM_BRANCH"`.
- Record `BEFORE=$(git rev-parse HEAD)`, run `git merge --no-edit "upstream/${UPSTREAM_BRANCH}"`, record `AFTER=$(git rev-parse HEAD)`.
- If `BEFORE != AFTER`, `run_git push origin "$TARGET_BRANCH"` and write `has_new_commits=true` to `$GITHUB_OUTPUT`; else write `has_new_commits=false`.

In `.github/actions/sync-fork/action.yml`:
- Define inputs (`upstream_repo`, `target_repo`, `token`, `upstream_branch` default `main`, `target_branch` default `main`) and output `has_new_commits: ${{ steps.sync.outputs.has_new_commits }}`.
- Single `shell: bash` step with `id: sync` passing inputs via `env:` (`UPSTREAM_REPO`, `TARGET_REPO`, `UPSTREAM_BRANCH`, `TARGET_BRANCH`, `SYNC_TOKEN`) and invoking `"${{ github.action_path }}/sync.sh"`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `bash scripts/tests/test-sync-fork.sh`
Expected: PASS (all 6 test cases pass, exit 0).

- [ ] **Step 5: Commit**

```bash
git add .github/actions/sync-fork/sync.sh .github/actions/sync-fork/action.yml scripts/tests/test-sync-fork.sh
git commit -m "ci: add local sync-fork composite action with tests"
```

---

### Task 2: AWS-Tested Upstream Workflows (`bot` & `panel`) + `deploy-test.yml` Concurrency

**Files:**
- Create: `.github/workflows/upstream-sync-bot.yml`
- Create: `.github/workflows/upstream-sync-panel.yml`
- Modify: `.github/workflows/deploy-test.yml` (top-level `concurrency:` and header comment referencing `upstream-sync.yml`)
- Test: `scripts/tests/test-workflows.rb`

**Interfaces:**
- Consumes:
  - `.github/actions/sync-fork` (from Task 1)
  - Existing `.github/workflows/build-and-push-bot.yml`, `build-and-push-cabinet.yml`, `build-and-push-rw-frontend.yml`, `build-and-push-rw-backend.yml`, `deploy-test.yml`, `deploy-prod-bot.yml`, `deploy-prod-panel.yml`
- Produces:
  - `.github/workflows/upstream-sync-bot.yml`
  - `.github/workflows/upstream-sync-panel.yml`
  - `deploy-test.yml` top-level `concurrency: { group: aws-test-env, cancel-in-progress: false }`
  - `scripts/tests/test-workflows.rb` validating YAML syntax, schedules, concurrency, job dependency graph, `if:` conditions, repo targets, and local `uses:` paths.

- [ ] **Step 1: Write the failing test `scripts/tests/test-workflows.rb`**

Create a Ruby test script (`ruby scripts/tests/test-workflows.rb`) using stdlib `yaml` that asserts:
1. `deploy-test.yml` parses cleanly, has top-level `concurrency` with `group == 'aws-test-env'` and `cancel-in-progress == false`, and comment on `workflow_call` no longer mentions the single `upstream-sync.yml`.
2. `upstream-sync-bot.yml`:
   - `on.schedule` has `cron: '0 20 * * 5'`.
   - `on.workflow_dispatch.inputs.service.options == ['all', 'bot', 'cabinet']`.
   - `concurrency` has `group == '${{ github.workflow }}'` and `cancel-in-progress == false`.
   - `sync-bot` uses `./.github/actions/sync-fork` with `upstream_repo: BEDOLAGA-DEV/remnawave-bedolaga-telegram-bot`, `target_repo: amster2k2x/remnawave-bedolaga-telegram-bot`.
   - `sync-cabinet` uses `./.github/actions/sync-fork` with `upstream_repo: BEDOLAGA-DEV/bedolaga-cabinet`, `target_repo: amster2k2x/remnawave-bedolaga-cabinet` (explicitly asserts no `amster2k2x/bedolaga-cabinet` typo).
   - `deploy-test` calls `./.github/workflows/deploy-test.yml` with `auto_destroy: false`, `needs` both `build-bot` and `build-cabinet`, `if` includes `!cancelled()`.
   - `deploy-prod-bot` calls `./.github/workflows/deploy-prod-bot.yml`, `needs` `deploy-test`, `build-bot`, `build-cabinet`, passes `image_tag` and `cabinet_tag` with `|| 'latest'`.
3. `upstream-sync-panel.yml`:
   - `on.schedule` has `cron: '5 5 * * 6'`.
   - `on.workflow_dispatch.inputs.service.options == ['all', 'remnawave-backend', 'remnawave-frontend']`.
   - `concurrency` has `group == '${{ github.workflow }}'` and `cancel-in-progress == false`.
   - `sync-remnawave-frontend` syncs `remnawave/frontend` → `amster2k2x/remnawave-frontend`; `sync-remnawave-backend` syncs `remnawave/backend` → `amster2k2x/remnawave-backend`.
   - `build-remnawave-backend` `needs` includes both `sync-remnawave-backend` and `build-remnawave-frontend`; `if` checks `needs.build-remnawave-frontend.result != 'failure'` AND `needs.build-remnawave-frontend.result == 'success'` (so frontend-only changes trigger backend rebuild and frontend failures block backend build).
   - `deploy-test` calls `./.github/workflows/deploy-test.yml` with `auto_destroy: false` and `needs: build-remnawave-backend`.
   - `deploy-prod-panel` calls `./.github/workflows/deploy-prod-panel.yml`, `needs: [deploy-test, build-remnawave-backend]`, passes `image_tag: ${{ needs.build-remnawave-backend.outputs.version }}`.
4. Every local `./.github/...` `uses:` target in all checked workflows exists on disk, and every `actions/checkout` uses SHA `3d3c42e5aac5ba805825da76410c181273ba90b1` with `sparse-checkout: .github/actions` and `persist-credentials: false`.

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: FAIL (`upstream-sync-bot.yml` and `upstream-sync-panel.yml` missing; `deploy-test.yml` missing `concurrency`).

- [ ] **Step 3: Update `.github/workflows/deploy-test.yml` and create `upstream-sync-bot.yml` & `upstream-sync-panel.yml`**

- In `.github/workflows/deploy-test.yml`:
  - Update line 36 comment from `# Called automatically by upstream-sync.yml after successful builds.` to `# Called automatically by upstream-sync-bot.yml and upstream-sync-panel.yml after successful builds.`
  - Add top-level `concurrency:` right after `permissions:`:
    ```yaml
    concurrency:
      group: aws-test-env
      cancel-in-progress: false
    ```
- Create `.github/workflows/upstream-sync-bot.yml` matching the exact jobs, permissions, `if:` expressions, sparse checkout + `./.github/actions/sync-fork`, `deploy-test` (`auto_destroy: false`), and `deploy-prod-bot` wiring.
- Create `.github/workflows/upstream-sync-panel.yml` matching the exact jobs, permissions, frontend-before-backend sequencing (`build-remnawave-backend` `if:` handling all 8 cases: backend-only, frontend-only, both, neither, frontend-failure, dispatch `all`/`remnawave-frontend`/`remnawave-backend`), `deploy-test` (`auto_destroy: false`), and `deploy-prod-panel` wiring.

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: PASS (all assertions green).

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/deploy-test.yml .github/workflows/upstream-sync-bot.yml .github/workflows/upstream-sync-panel.yml scripts/tests/test-workflows.rb
git commit -m "ci: add independent bot and panel upstream workflows with test-env concurrency"
```

---

### Task 3: Direct-to-Prod Upstream Workflows (`sub` & `node`)

**Files:**
- Create: `.github/workflows/upstream-sync-sub.yml`
- Create: `.github/workflows/upstream-sync-node.yml`
- Modify: `scripts/tests/test-workflows.rb`

**Interfaces:**
- Consumes:
  - `.github/actions/sync-fork` (from Task 1)
  - Existing `.github/workflows/build-and-push-rw-subscription-page.yml`, `build-and-push-rw-node.yml`, `deploy-prod-sub.yml`, `deploy-prod-nodes.yml`
- Produces:
  - `.github/workflows/upstream-sync-sub.yml`
  - `.github/workflows/upstream-sync-node.yml`

- [ ] **Step 1: Extend `scripts/tests/test-workflows.rb` with failing assertions for `sub` and `node`**

Add assertions to `scripts/tests/test-workflows.rb`:
1. `upstream-sync-sub.yml`:
   - `on.schedule` has `cron: '15 5 * * 6'`, `on.workflow_dispatch` present (no `service` input).
   - `concurrency`: `group == '${{ github.workflow }}'`, `cancel-in-progress == false`.
   - `sync-subscription-page` syncs `remnawave/subscription-page` → `amster2k2x/remnawave-subscription-page` via `./.github/actions/sync-fork`.
   - `build-subscription-page` calls `./.github/workflows/build-and-push-rw-subscription-page.yml`.
   - `deploy-prod-sub` calls `./.github/workflows/deploy-prod-sub.yml` directly with `needs: build-subscription-page` and `image_tag: ${{ needs.build-subscription-page.outputs.version }}`.
   - Does NOT reference `deploy-test.yml` anywhere.
2. `upstream-sync-node.yml`:
   - `on.schedule` has `cron: '25 5 * * 6'`, `on.workflow_dispatch` present (no `service` input).
   - `concurrency`: `group == '${{ github.workflow }}'`, `cancel-in-progress == false`.
   - `sync-remnawave-node` syncs `remnawave/node` → `amster2k2x/remnawave-node` via `./.github/actions/sync-fork`.
   - `build-remnawave-node` calls `./.github/workflows/build-and-push-rw-node.yml`.
   - `deploy-prod-nodes` calls `./.github/workflows/deploy-prod-nodes.yml` directly with `needs: build-remnawave-node` and `image_tag: ${{ needs.build-remnawave-node.outputs.version }}`.
   - Does NOT reference `deploy-test.yml` anywhere.

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: FAIL (`upstream-sync-sub.yml` and `upstream-sync-node.yml` do not exist yet).

- [ ] **Step 3: Create `.github/workflows/upstream-sync-sub.yml` and `.github/workflows/upstream-sync-node.yml`**

Create both workflows following the exact schema, permissions (`contents: read` at top level, `contents: read` + `packages: write` + `security-events: write` on build jobs, `contents: read` on prod deploy jobs), sparse checkout of `.github/actions`, `./.github/actions/sync-fork`, and direct `deploy-prod-*` handoff.

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/upstream-sync-sub.yml .github/workflows/upstream-sync-node.yml scripts/tests/test-workflows.rb
git commit -m "ci: add independent subscription and node upstream workflows"
```

---

### Task 4: Remove Legacy `upstream-sync.yml` and Update Documentation

**Files:**
- Delete: `.github/workflows/upstream-sync.yml`
- Modify: `README.md:159-172`
- Modify: `.docs/ROADMAP.md:107-119`
- Modify: `scripts/tests/test-workflows.rb`

**Interfaces:**
- Consumes: All 4 new `upstream-sync-*.yml` workflows from Tasks 2–3.
- Produces: Clean repository with zero references to the removed monolithic `upstream-sync.yml`.

- [ ] **Step 1: Extend `scripts/tests/test-workflows.rb` with failing cleanup & docs assertions**

Add assertions checking:
1. `.github/workflows/upstream-sync.yml` does NOT exist.
2. Every `.yml`/`.yaml` file under `.github/workflows/` parses cleanly with `YAML.load_file`.
3. `README.md`, `.docs/ROADMAP.md`, and `.github/workflows/deploy-test.yml` contain no bare `upstream-sync.yml` reference, and `README.md` lists `upstream-sync-bot.yml`, `upstream-sync-panel.yml`, `upstream-sync-sub.yml`, and `upstream-sync-node.yml`.

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: FAIL (`upstream-sync.yml` still exists and docs still reference it).

- [ ] **Step 3: Delete `.github/workflows/upstream-sync.yml` and update `README.md` & `.docs/ROADMAP.md`**

- Delete `.github/workflows/upstream-sync.yml`.
- Update `README.md` workflow listing (around line 162):
  ```diff
  -upstream-sync.yml       Saturday cron — syncs all 6 forks from upstream
  +upstream-sync-bot.yml   Friday 23:00 UTC+3 — sync + build + AWS test + prod (bot & cabinet)
  +upstream-sync-panel.yml Saturday 08:05 UTC+3 — sync + build + AWS test + prod (panel front & back)
  +upstream-sync-sub.yml   Saturday 08:15 UTC+3 — sync + build + prod (subscription page)
  +upstream-sync-node.yml  Saturday 08:25 UTC+3 — sync + build + prod (node fleet)
  ```
- Update `.docs/ROADMAP.md` Phase 1 architecture notes & tree (around lines 108–118) to reflect the 4 split `upstream-sync-*.yml` workflows and `.github/actions/sync-fork/`.

- [ ] **Step 4: Run full verification suite**

Run: `bash scripts/tests/test-sync-fork.sh && ruby scripts/tests/test-workflows.rb`
Expected: Both scripts PASS with exit code 0.

- [ ] **Step 5: Commit**

```bash
git rm .github/workflows/upstream-sync.yml
git add README.md .docs/ROADMAP.md scripts/tests/test-workflows.rb
git commit -m "ci: remove monolithic upstream-sync workflow and update docs"
```
