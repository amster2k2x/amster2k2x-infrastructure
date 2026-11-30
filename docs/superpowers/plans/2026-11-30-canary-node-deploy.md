# Canary Node Fleet Deployment (12 Nodes) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Convert `.github/workflows/deploy-prod-nodes.yml` from a 10-node `max-parallel: 2` rolling deploy with a single pre-flight `prod` gate into a 12-node 3-wave canary rollout (`node-01` auto-deploy → Gate 1 → `node-02..03` → Gate 2 → `node-04..12`), with unit/structure tests in `scripts/tests/test-workflows.rb` and updated documentation in `README.md`.

**Architecture:** `notify-start` triggers `deploy-canary` (`node-01`, `self-hosted`, no `environment:` gate). Once `deploy-canary` succeeds, `notify-canary` alerts Telegram while `approve-wave-2` (`environment: prod-nodes-wave-2`) pauses for manual approval; approving runs `deploy-wave-2` (`node-02..03`, `max-parallel: 2`). Once `deploy-wave-2` succeeds, `notify-wave-2` alerts Telegram while `approve-fleet` (`environment: prod-nodes-fleet`) pauses for manual approval; approving runs `deploy-fleet` (`node-04..12`, `max-parallel: 2`), followed by `notify-result` (`if: always()`) summarizing all downloaded node results and gate outcomes.

**Architecture Diagram:**

```mermaid
flowchart LR
    S["notify-start"] --> W1["deploy-canary (node-01)"]
    W1 --> N1["notify-canary"]
    W1 --> G1["approve-wave-2 (prod-nodes-wave-2)"]
    G1 --> W2["deploy-wave-2 (node-02..03)"]
    W2 --> N2["notify-wave-2"]
    W2 --> G2["approve-fleet (prod-nodes-fleet)"]
    G2 --> W3["deploy-fleet (node-04..12)"]
    W1 -.-> R["notify-result (always)"]
    G1 -.-> R
    W2 -.-> R
    G2 -.-> R
    W3 -.-> R
```

**Tech Stack:** GitHub Actions YAML, Bash, Ruby stdlib `yaml` (workflow validation tests).

**Spec:** [2026-11-30-canary-node-deploy-design.md](file:///Users/sam/Documents/IT/Dev/amster2k2x/infrastructure/amster2k2x-infrastructure/docs/superpowers/specs/2026-11-30-canary-node-deploy-design.md)

## Global Constraints

- Preserve `on.workflow_dispatch` and `on.workflow_call` with input `image_tag` (`required: false`, `default: 'latest'`, `type: string` on `workflow_call`) so `.github/workflows/upstream-sync-node.yml` requires zero changes.
- Keep all third-party actions pinned to their exact existing SHAs:
  - `appleboy/telegram-action@68ac04bda0e0f4755e24649161566b4b6732cc83 # v1.1.2`
  - `webfactory/ssh-agent@e83874834305fe9a4a2997156cb26c5de65a8555 # v0.10.0`
  - `actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2`
  - `actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2`
- Deploy jobs (`deploy-canary`, `deploy-wave-2`, `deploy-fleet`) run on `self-hosted` with `timeout-minutes: 10`; notify/approval jobs run on `ubuntu-latest`.
- Keep deploy steps inline in `.github/workflows/deploy-prod-nodes.yml` (do NOT add `actions/checkout` to the self-hosted deploy jobs).
- Do NOT modify `.github/workflows/upstream-sync-node.yml`, Terraform, or any pre-existing modified/untracked files (`docker/`, `nginx/`, `.vscode/`, `ansible/`, `terraform/`). Stage explicit file paths only with `git add`.

## Review Focus

1. **No unintended pre-canary gate:** `deploy-canary` has no `environment:` key and depends only on `notify-start` (no `approve-prod` job remains).
2. **Distinct GitHub Environments per gate:** `approve-wave-2` uses `prod-nodes-wave-2` and `approve-fleet` uses `prod-nodes-fleet` (distinct, neither equal to `prod`).
3. **Exact 12-node canary partition:** Wave 1 = `node-01` (`PROD_NODE_01_HOST`), Wave 2 = `node-02..03` (`PROD_NODE_02_HOST`, `PROD_NODE_03_HOST`), Wave 3 = `node-04..12` (`PROD_NODE_04_HOST`..`PROD_NODE_12_HOST`), with `max-parallel: 2` and `fail-fast: false` on Wave 2 and Wave 3.
4. **Partial/rejected/zero-artifact safety in `notify-result`:** `if: always()`, `needs` includes all 5 wave/gate jobs, `download-artifact` has `continue-on-error: true`, loop guards empty glob (`[ -e "$f" ] || continue`), and summary distinguishes `Stopped at Approval Gate` from node failures.
5. **Consistent `image_tag` fallback:** Every wave's SSH deploy command uses `export IMAGE_TAG=${{ inputs.image_tag || 'latest' }}`.

---

### Task 1: Write & Commit Approved Design Spec and Implementation Plan

**Files:**
- Create: `docs/superpowers/specs/2026-11-30-canary-node-deploy-design.md`
- Create: `docs/superpowers/plans/2026-11-30-canary-node-deploy.md`

- [x] **Step 1:** Write `docs/superpowers/specs/2026-11-30-canary-node-deploy-design.md`.
- [x] **Step 2:** Write `docs/superpowers/plans/2026-11-30-canary-node-deploy.md`.
- [ ] **Step 3: Commit**

```bash
git add docs/superpowers/specs/2026-11-30-canary-node-deploy-design.md docs/superpowers/plans/2026-11-30-canary-node-deploy.md
git commit -m "docs: add canary node deploy design spec and implementation plan"
```

---

### Task 2: TDD — Update `.github/workflows/deploy-prod-nodes.yml` and `scripts/tests/test-workflows.rb`

**Files:**
- Modify: `scripts/tests/test-workflows.rb`
- Modify: `.github/workflows/deploy-prod-nodes.yml`

- [ ] **Step 1: Write failing tests in `scripts/tests/test-workflows.rb`**

Add `# 6. deploy-prod-nodes.yml` assertions covering triggers, removal of `approve-prod` and `deploy-node`, `notify-start`, `deploy-canary` (auto-deploy, `PROD_NODE_01_HOST`, `inputs.image_tag || 'latest'`), `notify-canary`, `approve-wave-2` (`prod-nodes-wave-2`), `deploy-wave-2` (`node-02..03`), `notify-wave-2`, `approve-fleet` (`prod-nodes-fleet`), `deploy-fleet` (`node-04..12`), 12 unique nodes total, `notify-result` safety, and SHA-pinned actions.

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: FAIL against the existing 10-node rolling `deploy-prod-nodes.yml`.

- [ ] **Step 3: Implement `.github/workflows/deploy-prod-nodes.yml`**

Update `deploy-prod-nodes.yml` with the 9-job canary rollout (`notify-start`, `deploy-canary`, `notify-canary`, `approve-wave-2`, `deploy-wave-2`, `notify-wave-2`, `approve-fleet`, `deploy-fleet`, `notify-result`) across `PROD_NODE_01_HOST`–`PROD_NODE_12_HOST`.

- [ ] **Step 4: Run test to verify it passes**

Run: `ruby scripts/tests/test-workflows.rb`
Expected: `ALL WORKFLOW TESTS PASSED` (exit 0).

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/deploy-prod-nodes.yml scripts/tests/test-workflows.rb
git commit -m "ci: switch deploy-prod-nodes to 12-node canary rollout"
```

---

### Task 3: Update `README.md` and Run Full Verification

**Files:**
- Modify: `README.md`
- Modify: `scripts/tests/test-workflows.rb`

- [ ] **Step 1: Update `README.md` node fleet count (12 nodes / 14+ VPS) and canary strategy**
- [ ] **Step 2: Add `README.md` canary check to `scripts/tests/test-workflows.rb`**
- [ ] **Step 3: Run full verification suite**

Run: `ruby scripts/tests/test-workflows.rb && bash scripts/tests/test-sync-fork.sh`
Expected: Both scripts PASS (exit 0).

- [ ] **Step 4: Verify git status & diff**

Run: `git status`
Expected: Pre-existing dirty/untracked files untouched.

- [ ] **Step 5: Commit**

```bash
git add README.md scripts/tests/test-workflows.rb
git commit -m "docs: update README for 12-node canary deployment strategy"
```
