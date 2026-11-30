# Canary Node Fleet Deployment (12 Nodes) — Design Spec

**Date:** 2026-11-30
**Status:** Approved

## Intent & Why

`.github/workflows/deploy-prod-nodes.yml` currently runs a single `approve-prod` gate (`environment: prod`) followed by a `max-parallel: 2` rolling deployment across 10 nodes (`PROD_NODE_01_HOST`–`PROD_NODE_10_HOST`). Because node updates skip AWS `deploy-test.yml`, deploying two nodes at a time across the fleet without a manual verification step leaves no chance to catch regressions on a single canary first.

This change switches `deploy-prod-nodes.yml` to a 3-wave canary rollout across 12 nodes (`PROD_NODE_01_HOST`–`PROD_NODE_12_HOST`): auto-deploy `node-01` for manual testing, then approve Wave 2 (`node-02`, `node-03`), then approve Wave 3 (`node-04`–`node-12`).

## Goals / Non-goals / Anti-goals

- **Goals:**
  - Auto-deploy **Wave 1** (`deploy-canary`: `node-01` / `PROD_NODE_01_HOST`) with no pre-approval gate.
  - Notify Telegram (`notify-canary`), pause at **Gate 1** (`approve-wave-2`, `environment: prod-nodes-wave-2`), then deploy **Wave 2** (`deploy-wave-2`: `node-02`, `node-03`).
  - Notify Telegram (`notify-wave-2`), pause at **Gate 2** (`approve-fleet`, `environment: prod-nodes-fleet`), then deploy **Wave 3** (`deploy-fleet`: `node-04`–`node-12`).
  - Expand the fleet to 12 nodes (`PROD_NODE_01_HOST`–`PROD_NODE_12_HOST`).
  - Preserve the `workflow_dispatch` / `workflow_call` interface (`image_tag`, default `'latest'`) so `.github/workflows/upstream-sync-node.yml` needs no changes.
  - Update `notify-result` to summarize all waves cleanly (including partial runs when a gate is rejected or a wave fails), add tests in `scripts/tests/test-workflows.rb`, and update `README.md`.
- **Non-goals:**
  - Modifying `.github/workflows/upstream-sync-node.yml`, Terraform, untracked `ansible/` files, or adding automated node health probes.
- **Anti-goals:**
  - Reusing one GitHub Environment across multiple gates (GitHub evaluates environment reviewers per job).
  - Restarting all 9 Wave 3 nodes simultaneously.
  - Advancing to the next gate after a failed wave.
  - Crashing `notify-result` on empty artifact globs when a gate is rejected early.

## Constraints

- **One-time GitHub settings:**
  - Create GitHub Environments `prod-nodes-wave-2` and `prod-nodes-fleet` with required reviewers.
  - Ensure `PROD_NODE_11_HOST` and `PROD_NODE_12_HOST` secrets exist (in addition to `PROD_NODE_01_HOST`–`PROD_NODE_10_HOST`).
- Keep all third-party actions pinned to their exact existing SHAs:
  - `appleboy/telegram-action@68ac04bda0e0f4755e24649161566b4b6732cc83 # v1.1.2`
  - `webfactory/ssh-agent@e83874834305fe9a4a2997156cb26c5de65a8555 # v0.10.0`
  - `actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2`
  - `actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2`
- Deploy jobs (`deploy-canary`, `deploy-wave-2`, `deploy-fleet`) run on `self-hosted` with `timeout-minutes: 10`; notify/approval jobs run on `ubuntu-latest`.
- Keep deploy steps inline in `deploy-prod-nodes.yml` (no `actions/checkout` on self-hosted deploy jobs).

## Approaches Considered

1. **Two dedicated GitHub Environments (`prod-nodes-wave-2` + `prod-nodes-fleet`) — Chosen.** Zero runner wait cost, explicit wave labels in the GitHub Actions UI, matches `test-gate` in `deploy-test.yml`, and works seamlessly with `upstream-sync-node.yml`.
2. **One new Environment (`prod-nodes-wave-2`) + reuse `prod` for Wave 3** — Rejected: ambiguous `prod` label in the UI and mixes node-fleet deployment history with panel/bot/sub deployments.
3. **Manual `workflow_dispatch` wave selector (`canary | wave-2 | fleet`)** — Rejected: requires manually copying `image_tag` across three separate runs and loses a single unified 12-node summary.

## Design Decisions

- **Auto-deploy canary:** `deploy-canary` (`node-01`) has no `environment:` gate and runs immediately after `notify-start`.
- **Parallel notify + gate:** `notify-canary` and `approve-wave-2` both depend on `deploy-canary` (and `notify-wave-2` + `approve-fleet` both depend on `deploy-wave-2`) so Telegram issues never block the GitHub approval UI.
- **Wave 2 & Wave 3 matrix:** `max-parallel: 2` and `fail-fast: false` for both `deploy-wave-2` (`node-02`–`node-03`) and `deploy-fleet` (`node-04`–`node-12`).
- **Halt on wave failure:** `approve-wave-2` only runs if `deploy-canary` succeeds; `approve-fleet` only runs if `deploy-wave-2` succeeds.
- **Result summary:** `notify-result` (`if: always()`, `needs: [deploy-canary, approve-wave-2, deploy-wave-2, approve-fleet, deploy-fleet]`) uses `continue-on-error: true` on `download-artifact`, guards empty globs (`[ -e "$f" ] || continue`), and distinguishes `Succeeded`, `Some Nodes Failed`, `Stopped at Approval Gate`, `Cancelled`, and `Incomplete`.
