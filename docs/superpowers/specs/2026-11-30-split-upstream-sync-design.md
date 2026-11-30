# Split `upstream-sync.yml` into 4 Independent Workflows — Design Spec

**Date:** 2026-11-30
**Status:** Approved

## Intent & Why

`.github/workflows/upstream-sync.yml` currently orchestrates all 6 fork syncs, 6 builds, AWS `deploy-test`, and 4 production deploys in a single workflow run. That makes the GitHub Actions run graph chaotic and hard to follow. Splitting it into 4 independent workflows isolates each service stack with its own run graph, trigger, and schedule.

## Goals / Non-goals / Anti-goals

- **Goals:**
  - Replace `upstream-sync.yml` with 4 independent workflows:
    1. **Bot + Cabinet** (`upstream-sync-bot.yml`): Friday 23:00 UTC+3 (`0 20 * * 5`), includes AWS `deploy-test` (`auto_destroy: false`) then `deploy-prod-bot.yml`.
    2. **Remnawave Panel (Frontend + Backend)** (`upstream-sync-panel.yml`): Saturday 08:05 UTC+3 (`5 5 * * 6`), includes AWS `deploy-test` (`auto_destroy: false`) then `deploy-prod-panel.yml`.
    3. **Remnawave Subscription** (`upstream-sync-sub.yml`): Saturday 08:15 UTC+3 (`15 5 * * 6`), skips AWS `deploy-test` and calls `deploy-prod-sub.yml` directly (still gated by `environment: prod`).
    4. **Remnawave Node** (`upstream-sync-node.yml`): Saturday 08:25 UTC+3 (`25 5 * * 6`), skips AWS `deploy-test` and calls `deploy-prod-nodes.yml` directly (still gated by `environment: prod`).
  - Extract fork-syncing into a local composite action `.github/actions/sync-fork` using a single `target_repo` input.
  - Fix the `sync-cabinet` repo typo (`amster2k2x/bedolaga-cabinet` → `amster2k2x/remnawave-bedolaga-cabinet`).
  - Sequence `remnawave-frontend` before `remnawave-backend` in `upstream-sync-panel.yml` and rebuild `remnawave-backend` whenever `remnawave-frontend` builds.
  - Guard the shared AWS test stack with a repository-wide concurrency group (`aws-test-env`, `cancel-in-progress: false`) in `deploy-test.yml`.
  - Update references in `deploy-test.yml`, `README.md`, and `.docs/ROADMAP.md`.
- **Non-goals:**
  - Changing Terraform, Ansible, `build-and-push-*.yml` internals, or `deploy-prod-*.yml` internals.
- **Anti-goals:**
  - Concurrent Terraform state lock clashes on `build/test/terraform.tfstate`.
  - Silently cancelled test runs or self-deadlocking concurrency groups.
  - Composite-action workspace wipeout from nested `actions/checkout` at `$GITHUB_WORKSPACE`.

## Constraints

- Single shared AWS test environment (`build/test/terraform.tfstate` with `use_lockfile=true`, cluster `amster2k2x-test`, Dynu DNS `*.test.amster2k2x.mywire.org`) paused at `test-gate` when `auto_destroy: false`.
- Forked repos contain local commits (caller workflows), so sync must support merge commits (`git merge --no-edit`), not `--ff-only`.
- `remnawave-backend` downloads `remnawave-frontend`'s `latest` GitHub Release zip at Docker build time.
- All `deploy-prod-*` workflows already enforce `environment: prod` manual approval gates.

## Approaches Considered

1. **4 independent workflows + 1 local composite action (`.github/actions/sync-fork`) — Chosen.** Flattest GitHub Actions run graph (no nested sync sub-boxes), DRY sync logic in one place, single `target_repo` input prevents checkout/sync repo mismatches.
2. **4 independent workflows + 1 reusable sync workflow (`sync-fork-template.yml`)** — Rejected: adds another workflow entry in the Actions sidebar and extra nested job boxes in every run graph.
3. **4 self-contained workflows (inline sync steps)** — Rejected: duplicates sync boilerplate and pinned action SHAs across 6 jobs.

## Design Decisions

- **Local composite action (`.github/actions/sync-fork/`):**
  - Inputs: `upstream_repo` (required), `target_repo` (required), `token` (required), `upstream_branch` (default `main`), `target_branch` (default `main`).
  - Output: `has_new_commits` (`true` / `false`).
  - Pure `git` script (`sync.sh`) running inside a temporary directory under `${RUNNER_TEMP:-/tmp}` (never touching `$GITHUB_WORKSPACE/.github/actions/sync-fork/`). Authenticates via `git -c http.extraheader=...` using base64-encoded `x-access-token:<token>` so the token is never written to `.git/config` or logged.
- **Concurrency:**
  - `deploy-test.yml`: top-level `concurrency: { group: aws-test-env, cancel-in-progress: false }`.
  - Each of the 4 `upstream-sync-*.yml` workflows: top-level `concurrency: { group: ${{ github.workflow }}, cancel-in-progress: false }` (distinct from `aws-test-env` to avoid caller/callee deadlock).
- **Schedules (UTC / UTC+3):**
  - `upstream-sync-bot.yml`: `0 20 * * 5` (Fri 20:00 UTC / 23:00 UTC+3)
  - `upstream-sync-panel.yml`: `5 5 * * 6` (Sat 05:05 UTC / 08:05 UTC+3)
  - `upstream-sync-sub.yml`: `15 5 * * 6` (Sat 05:15 UTC / 08:15 UTC+3)
  - `upstream-sync-node.yml`: `25 5 * * 6` (Sat 05:25 UTC / 08:25 UTC+3)
