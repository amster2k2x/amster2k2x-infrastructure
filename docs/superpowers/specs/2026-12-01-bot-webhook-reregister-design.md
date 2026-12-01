# Bot Blue-Green Telegram Webhook Re-Registration — Design Spec

**Date:** 2026-12-01
**Status:** Approved

## Intent & Why

During blue-green deploys of `remnawave-bedolaga-telegram-bot`, `.github/workflows/deploy-prod-apps-template.yml` starts the new slot (which calls `setWebhook` on startup), switches nginx to the new slot, and then runs `docker compose stop` on the old slot. The old container's `SIGTERM` shutdown hook calls Telegram's `deleteWebhook`, unregistering the webhook so the new live container stops receiving Telegram updates.

Modifying the upstream bot repository is not allowed. The existing `register-webhook` job in `.github/workflows/deploy-prod-bot.yml` also fails to solve this cleanly because it uses `secrets.TELEGRAM_BOT_TOKEN` (the CI notification bot), omits `secret_token` and `allowed_updates`, introduces a 20–45s runner startup gap, and is skipped on rollback (where stopping the failed new slot also calls `deleteWebhook`).

This change keeps graceful `docker compose stop` and re-registers/verifies the Telegram webhook immediately on the VPS from the live active container's own environment on both normal swaps and health-check rollbacks.

## Goals / Non-goals / Anti-goals

- **Goals:**
  - Keep graceful `docker compose stop` for the old bot slot.
  - Re-register and verify the Telegram webhook immediately after stopping a bot container on both normal swaps and health-check rollbacks, within the same VPS SSH job.
  - Read `BOT_TOKEN`, `WEBHOOK_URL`, `WEBHOOK_PATH`, `WEBHOOK_SECRET_TOKEN`, and `BOT_RUN_MODE` directly from the live container via `docker exec`, avoiding GitHub secret duplication or host `jq`/`.env` parsing.
  - Snapshot `url`, `allowed_updates`, and `max_connections` via `getWebhookInfo` before stopping so those settings are preserved.
  - Remove the broken `register-webhook` job from `.github/workflows/deploy-prod-bot.yml`.
- **Non-goals:**
  - Modifying the bot repository, `docker/compose/prod/docker-compose-bot.yml`, or panel/cabinet deploy behavior (`reregister_telegram_webhook` defaults to `false`).
- **Anti-goals:**
  - Passing `drop_pending_updates=true` when re-registering the webhook.
  - Printing `BOT_TOKEN` or `WEBHOOK_SECRET_TOKEN` to command-line arguments, stdout, stderr, or exception messages.
  - Letting the `Rollback` step stop the live `target` slot if a post-`swap` step fails.

## Constraints

- The bot container provides Python 3 with `urllib.request` / stdlib (zero third-party or host `jq` dependency).
- Shell scripts must be compatible with both macOS Bash 3.2 and Linux Bash.
- Preserve existing `workflow_call` / `workflow_dispatch` inputs on `deploy-prod-bot.yml` and `deploy-prod-apps-template.yml`.
- Keep all third-party GitHub Actions pinned to their existing 40-char SHAs.

## Approaches Considered

1. **Graceful stop + immediate VPS-side webhook re-registration from live container env — Chosen.** Preserves clean shutdown for DB/payment/scheduler tasks, avoids secret drift, covers rollbacks, and shrinks the webhook gap to ~1s.
2. **Drain traffic + `SIGKILL` old bot slot** — Rejected: 0ms webhook gap, but risks interrupting in-process background tasks mid-tick.
3. **Hybrid (`SIGKILL` + VPS `getWebhookInfo` auto-heal)** — Rejected: carries the same `SIGKILL` trade-off with more moving parts.

## Design Decisions

- **Helper script (`scripts/reregister-telegram-webhook.sh`):**
  - `snapshot <container> <snapshot_file>`: best-effort (never aborts a deploy); checks container running state, calls `getWebhookInfo` inside `<container>` via `docker exec -i`, and writes `url`, `allowed_updates`, and `max_connections` atomically (`chmod 600`) only when non-empty.
  - `restore <container> [snapshot_file]`: strict; skips cleanly when `BOT_RUN_MODE=polling`, computes `WEBHOOK_URL` + `WEBHOOK_PATH` (avoiding duplicate path suffix, falling back to snapshot `url`), sends `setWebhook` with `drop_pending_updates=false`, optional `secret_token`, and snapshot `allowed_updates`/`max_connections` with retries on transient errors, verifies `getWebhookInfo` matches, and removes `<snapshot_file>` on exit.
- **Template workflow (`.github/workflows/deploy-prod-apps-template.yml`):**
  - Optional boolean input `reregister_telegram_webhook` (default `false`).
  - Copies `scripts/reregister-telegram-webhook.sh` to `/tmp/` when enabled.
  - Snapshots `active` pre-deploy (for rollback), refreshes snapshot from `target` post-`swap`, and restores on `target` immediately after `Stop old slot`.
  - Guards `Rollback` with `&& steps.swap.outcome != 'success'` and restores on `active` after stopping the failed `target` slot when `reregister_telegram_webhook` is `true`.
- **Bot workflow (`.github/workflows/deploy-prod-bot.yml`):**
  - Passes `reregister_telegram_webhook: true` to `deploy-bot` and removes `register-webhook`.
