# Runbook: Writing-assistant coordinated launch (cold-start) & artifact promotion

**Scope:** the first prod appearance of the writing assistant, and every later
promotion of its data artifacts. Implements ADR 027 §6 / §6a (artifact promotion
& rollout).

## Why this is a runbook and not just a deploy

A deploy ships **code**. The assistant's quality rests on two artifacts that are
**not** git artifacts and must never ride a code deploy automatically:

1. **the shared voice LoRA adapter** — on the shared Modal volume
   `stacks-lora-adapters`, served to every author;
2. **the craft-knowledge index** — platform-curated craft chunks + embeddings in
   the branched Postgres (prod Neon project `square-art-39019825`;
   staging/preview `royal-boat-46711655`).

These reach prod by a **deliberate, gated, atomic, reversible** promote — never
automatically on a code deploy. **One version in prod, env-isolated:** prod
serves only prod-scoped artifacts, and prod can never read a preview-built one.

## Invariants (what the machinery guarantees)

- **Env-isolation.** The adapter lives under a per-scope subtree of the shared
  volume: prod serves only `/adapters/prod/shared`; a preview trains/serves only
  `/adapters/preview/shared`. The dialogue server resolves the subtree from
  `ARTIFACT_SCOPE` (set by the deploy), so prod cannot even form the preview
  path. The craft index is isolated by Neon project (prod vs staging/preview),
  and `scripts/promote-assistant-artifacts.sh` refuses a prod promote pointed at
  a preview branch connection or the staging project.
- **The eval is a hard prod gate.** `EVAL_ASSISTANT_REQUIRED=1` makes
  `mix eval.assistant --live --judge` block a prod promote that scores below the
  recorded per-dimension baseline — mirroring `EVAL_VISION_REQUIRED` for vision.
  On a preview it is report-only (cold-start variance would red it falsely).
- **Reversible.** Promoting a new adapter keeps the previous one
  (`<dir>.previous`), so rollback restores the exact prior weights. Clearing the
  `SHIPPED` marker is an instant revert to **RAG-only (the base model)**, which
  is always the safe default — if the adapter's privacy ship-gate did not clear,
  no marker is written and RAG-only stays in place.

## Prerequisite — record the real eval baseline (once)

`scripts/check-assistant-promoted.sh` **blocks promotion while the baseline is a
placeholder.** Before the first launch:

1. On a deployment with the live dialogue model + the Modal judge reachable, run:
   `DIALOGUE_SERVICE_URL=… LLM_SERVICE_URL=… just run mix eval.assistant --live --judge --record`
2. Ensure `apps/core/priv/eval/assistant_baseline.json` has `"placeholder": false`.
3. `bash scripts/check-assistant-promoted.sh` → must print `OK`.

The **first** promote records the baseline (there is no prior version to regress
from) once the eval runs cleanly and (for the adapter) the privacy gate passes;
every promote after it follows the normal no-regression rule.

## Coordinated launch sequence

1. **Merge the code to `main`.** `deploy-production.yml` → `deploy-stack.sh
   --production` deploys the serving code + the Modal services. On prod this runs
   `EVAL_ASSISTANT_REQUIRED=1 mix eval.assistant --live --judge` and **stops the
   deploy on a regression** (or on an eval that could not run as a gate).

2. **Promote the shared adapter (prod scope).** On your Modal account:
   `cd apps/vision && ARTIFACT_SCOPE=prod modal run app/lora/modal_app.py --corpus-dir <corpus> --scope prod`
   - Trains into `/adapters/prod/shared`, snapshotting the previous adapter.
   - Runs the privacy ship-gate (canary + extraction + base-controlled MIA).
   - Writes the `SHIPPED` marker **only if the gate cleared it**; otherwise the
     marker is removed and RAG-only serves.

3. **Promote the craft index (prod scope).** Ingest craft docs via the owner-only
   ingest endpoint against **prod**. A deploy READS this store; it is re-embedded
   only when the owner adds or revises craft content, never on deploy.

4. **Run the gated promote wrapper** (ties the above together, with the gate +
   isolation assertions):
   - Dry isolation check first: `just promote-assistant --production --check-isolation`
   - Full gated promote: `just promote-assistant --production`

## Rollback

- **Adapter, instant:** clear the prod `SHIPPED` marker → RAG-only (base model).
- **Adapter, to the prior version:** `restore_previous` on `/adapters/prod/shared`
  (restores `/adapters/prod/shared.previous`), then re-mark if desired.
- **Craft index:** it is prod Postgres data — restore via the DB (Neon instant
  restore / re-ingest the prior craft source). It is outside the per-user erasure
  path (platform content), but it is encrypted at rest.

## If the adapter gate fails

Do nothing else: **RAG-only is the designed safe default.** The assistant serves
the base model with the RAG arms (per-user corpus, shared craft, public sources)
and the coaching prompt. The adapter is a voice enhancement that ships only when
it both clears the privacy ship-gate and beats the coaching prompt on voice.
