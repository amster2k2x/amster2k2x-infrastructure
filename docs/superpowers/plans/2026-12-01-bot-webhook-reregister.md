# Bot Blue-Green Telegram Webhook Re-Registration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate the Telegram webhook loss caused by `docker compose stop` on the old bot slot during blue-green deploys by re-registering and verifying the webhook on the VPS from the live container's environment after both normal swaps and rollbacks.

**Architecture:** `deploy-prod-apps-template.yml` gains an opt-in `reregister_telegram_webhook` boolean input (enabled only in `deploy-prod-bot.yml`). When enabled, the workflow copies `scripts/reregister-telegram-webhook.sh` to the VPS, snapshots `getWebhookInfo` before stopping containers, runs `restore` against the live slot immediately after `Stop old slot` (or after stopping the failed `target` slot on `Rollback`), and removes the separate `register-webhook` job from `deploy-prod-bot.yml`.

**Architecture Diagram:**

```mermaid
sequenceDiagram
    participant GHA as deploy-prod-apps-template
    participant Active as Live Slot
    participant Target as New Slot
    participant TG as Telegram API

    GHA->>Active: snapshot getWebhookInfo → /tmp/tg-webhook.json
    GHA->>Target: up -d + health-check + nginx swap
    GHA->>Target: refresh snapshot getWebhookInfo
    GHA->>Active: docker compose stop (SIGTERM → deleteWebhook)
    GHA->>Target: restore (setWebhook + getWebhookInfo verify)
    Target->>TG: setWebhook (url, secret_token, allowed_updates)
```

**Tech Stack:** Bash (3.2+ compatible), Python 3 stdlib (`urllib.request`, `json`), GitHub Actions YAML, Ruby stdlib `yaml`.

**Spec:** [2026-12-01-bot-webhook-reregister-design.md](file:///Users/sam/Documents/IT/Dev/amster2k2x/infrastructure/amster2k2x-infrastructure/docs/superpowers/specs/2026-12-01-bot-webhook-reregister-design.md)

## Global Constraints

- Never modify the bot repository, `docker/compose/prod/docker-compose-bot.yml`, or panel/cabinet deploy behavior (`reregister_telegram_webhook` defaults to `false`).
- Never pass `drop_pending_updates=true` to `setWebhook`.
- Never leak `BOT_TOKEN` or `WEBHOOK_SECRET_TOKEN` to `docker exec` args, stdout, stderr, or exception messages.
- Keep shell scripts compatible with macOS Bash 3.2 and Linux Bash; use Python 3 stdlib only inside containers.
- Keep all third-party GitHub Actions pinned to their existing 40-char SHAs.

## Review Focus

1. **Secret non-leakage:** `BOT_TOKEN` and `WEBHOOK_SECRET_TOKEN` never appear in `docker exec` args, stdout, stderr, or `URLError`/`HTTPError` logs.
2. **Pre-existing snapshot preservation:** A failed or empty `snapshot` call never overwrites an existing valid snapshot file.
3. **URL normalization:** `WEBHOOK_URL` ending with `WEBHOOK_PATH` does not produce a doubled `/webhook/webhook` path.
4. **Post-swap failure safety:** `Rollback` never stops the live `target` slot if a post-`swap` step fails (`steps.swap.outcome != 'success'`).
5. **Polling mode safety:** `BOT_RUN_MODE=polling` skips `snapshot` and `restore` cleanly with exit 0 and zero Telegram API calls.

---

### Task 1: Save & Commit Approved Design Spec and Implementation Plan

**Files:**
- Create: `docs/superpowers/specs/2026-12-01-bot-webhook-reregister-design.md`
- Create: `docs/superpowers/plans/2026-12-01-bot-webhook-reregister.md`

- [x] **Step 1:** Write `docs/superpowers/specs/2026-12-01-bot-webhook-reregister-design.md`.
- [x] **Step 2:** Write `docs/superpowers/plans/2026-12-01-bot-webhook-reregister.md`.
- [ ] **Step 3: Commit**

```bash
git add docs/superpowers/specs/2026-12-01-bot-webhook-reregister-design.md docs/superpowers/plans/2026-12-01-bot-webhook-reregister.md
git commit -m "docs: add bot blue-green webhook re-registration spec and plan"
```

---

### Task 2: TDD — `scripts/reregister-telegram-webhook.sh` and `scripts/tests/test-reregister-webhook.sh`

**Files:**
- Create: `scripts/tests/test-reregister-webhook.sh`
- Create: `scripts/reregister-telegram-webhook.sh`

- [ ] **Step 1: Write failing unit tests in `scripts/tests/test-reregister-webhook.sh`** covering all 9 cases (mocked `docker` + `sitecustomize.py` `urlopen` shim, zero network/ports).
- [ ] **Step 2: Run `bash scripts/tests/test-reregister-webhook.sh`** to verify failure before implementation.
- [ ] **Step 3: Implement `scripts/reregister-telegram-webhook.sh`** (`snapshot` and `restore` subcommands) and `chmod +x`.
- [ ] **Step 4: Run `bash -n scripts/reregister-telegram-webhook.sh && bash scripts/tests/test-reregister-webhook.sh`** and verify all 9 tests pass.
- [ ] **Step 5: Commit**

```bash
git add scripts/reregister-telegram-webhook.sh scripts/tests/test-reregister-webhook.sh
git commit -m "feat: add VPS-side Telegram webhook snapshot and restore script"
```

---

### Task 3: TDD — Update Workflows and `scripts/tests/test-workflows.rb`

**Files:**
- Modify: `scripts/tests/test-workflows.rb`
- Modify: `.github/workflows/deploy-prod-apps-template.yml`
- Modify: `.github/workflows/deploy-prod-bot.yml`

- [ ] **Step 1: Add section `# 8. Blue-green Telegram webhook re-registration` to `scripts/tests/test-workflows.rb`**.
- [ ] **Step 2: Run `ruby scripts/tests/test-workflows.rb`** to verify the new assertions fail.
- [ ] **Step 3: Update `.github/workflows/deploy-prod-apps-template.yml` and `.github/workflows/deploy-prod-bot.yml`**.
- [ ] **Step 4: Run `ruby scripts/tests/test-workflows.rb`** and verify `ALL WORKFLOW TESTS PASSED`.
- [ ] **Step 5: Commit**

```bash
git add .github/workflows/deploy-prod-apps-template.yml .github/workflows/deploy-prod-bot.yml scripts/tests/test-workflows.rb
git commit -m "ci: re-register Telegram webhook on VPS after bot slot stop and rollback"
```

---

### Task 4: Full Verification

- [ ] Run `bash -n scripts/reregister-telegram-webhook.sh`
- [ ] Run `bash scripts/tests/test-reregister-webhook.sh`
- [ ] Run `ruby scripts/tests/test-workflows.rb`
- [ ] Run `bash scripts/tests/test-sync-fork.sh`
- [ ] Run `git status && git log --oneline -n 5 && git stash list`
