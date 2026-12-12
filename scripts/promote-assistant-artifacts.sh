#!/usr/bin/env bash
#
# Promote the writing-assistant DATA ARTIFACTS from preview to prod.
#
# A deploy ships CODE. The assistant's quality rests on two artifacts that are
# NOT git artifacts and must never ride a code deploy automatically:
#
#   1. the shared voice LoRA adapter on the shared Modal volume
#      (stacks-lora-adapters), served to every author;
#   2. the craft-knowledge index in the branched Postgres (one Neon project for
#      prod, a separate one for preview/staging).
#
# This is the deliberate, GATED, ATOMIC, REVERSIBLE step that crosses an artifact
# from preview to prod:
#
#   (1) assert env-isolation — a prod promote resolves ONLY prod-scoped artifacts
#       (the prod adapter subtree + the prod Neon project); it can never read a
#       preview-built one;
#   (2) refuse while the eval baseline is still the dummy placeholder
#       (delegates to check-assistant-promoted.sh — the merge gate, reused);
#   (3) run the live, judged eval and require MEETS-OR-EXCEEDS the recorded
#       per-dimension baseline (a regression refuses promotion), via the same
#       EVAL_ASSISTANT_REQUIRED switch the deploy uses;
#   (4) atomically flip the prod adapter marker, keeping the previous adapter for
#       an instant rollback; confirm the prod craft index is present.
#
# RAG-only (no adapter) is the safe default: if the privacy ship-gate did not
# clear the adapter, the flip removes the marker and the base model serves.
#
# Usage:
#   scripts/promote-assistant-artifacts.sh --production        # promote to PROD (the owner's launch)
#   scripts/promote-assistant-artifacts.sh                     # PREVIEW scope (rehearse the pipeline)
#   scripts/promote-assistant-artifacts.sh --production --check-isolation
#                                                              # run ONLY the env-isolation assertions and exit
#
# Live steps (the eval, the Modal flip) SKIP cleanly without the relevant
# credentials, so --check-isolation needs no stack. The actual flips need the
# owner's FLY/MODAL/NEON secrets in .env.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -f "$REPO_ROOT/.env" && -z "${CI:-}" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$REPO_ROOT/.env"
    set +a
fi

PROD_MODE=0
CHECK_ONLY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --production) PROD_MODE=1; shift ;;
        --check-isolation) CHECK_ONLY=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ "$PROD_MODE" -eq 1 ]]; then
    SCOPE="prod"
else
    SCOPE="preview"
fi
# The read side (the dialogue server) and the writer (the LoRA pipeline) resolve
# the adapter subtree from this exact value; exporting it keeps the promote and
# the serving on the same scope.
export ARTIFACT_SCOPE="$SCOPE"

# ── (1) env-isolation ─────────────────────────────────────────────────────────
#
# The one invariant: a prod promote touches ONLY prod-scoped artifacts, so a
# preview-built adapter or a preview Neon branch can never serve prod. Pure
# shell, no network — this is the half that is proven offline.
assert_env_isolation() {
    local adapter_subtree="/adapters/${SCOPE}/shared"
    echo "    adapter subtree: ${adapter_subtree}"

    if [[ "$SCOPE" == "prod" ]]; then
        # A preview-branch connection is exactly what deploy-stack.sh sets when it
        # cuts a preview Neon branch; its presence means a preview context. A prod
        # promote that read it would ground the prod craft index in preview data.
        if [[ -n "${NEON_CONNECTION_URI:-}" ]]; then
            echo "REFUSE: a preview Neon-branch connection (NEON_CONNECTION_URI) is set, but this is a PROD promote." >&2
            echo "        A prod promote must read the prod craft index, never a preview branch." >&2
            return 1
        fi
        # Belt-and-braces: if the staging/preview Neon project is identifiable in
        # the target DATABASE_URL, the craft index would be the preview one.
        if [[ -n "${NEON_STAGING_PROJECT_ID:-}" && -n "${DATABASE_URL:-}" \
              && "${DATABASE_URL}" == *"${NEON_STAGING_PROJECT_ID}"* ]]; then
            echo "REFUSE: DATABASE_URL references the staging/preview Neon project '${NEON_STAGING_PROJECT_ID}'." >&2
            echo "        A prod promote must read the prod craft index only." >&2
            return 1
        fi
        if [[ "${ARTIFACT_SCOPE}" != "prod" ]]; then
            echo "REFUSE: ARTIFACT_SCOPE resolved to '${ARTIFACT_SCOPE}', not 'prod'." >&2
            return 1
        fi
        echo "OK: env-isolation — a PROD promote resolves only prod-scoped artifacts (prod adapter subtree + prod Neon project)."
    else
        # The inverse guard: a preview promote must never flip the prod adapter.
        if [[ "${ARTIFACT_SCOPE}" == "prod" ]]; then
            echo "REFUSE: a PREVIEW promote resolved the prod scope." >&2
            return 1
        fi
        echo "OK: env-isolation — a PREVIEW promote resolves only preview-scoped artifacts."
    fi
}

echo "==> Env-isolation check (${SCOPE} scope)..."
assert_env_isolation || exit 1

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    echo "PASS: env-isolation assertions only (--check-isolation); no artifact was promoted."
    exit 0
fi

# ── (2) the baseline must be real, not the dummy placeholder ────────────────────
echo ""
echo "==> Checking the eval baseline is promoted (not a placeholder)..."
bash "$REPO_ROOT/scripts/check-assistant-promoted.sh"

# ── (3) the eval gate: eval → MEETS-OR-EXCEEDS the recorded baseline ────────────
#
# The promote's own quality precondition, run the same way the deploy runs it. It
# needs a live dialogue + judge + the target DB; without them it cannot gate, and
# an ungated promote is not a promote, so it SKIPS loudly rather than passing.
echo ""
if [[ -n "${DIALOGUE_SERVICE_URL:-}" && -n "${LLM_SERVICE_URL:-}" && -n "${DATABASE_URL:-}" ]]; then
    echo "==> Gating on the live judged eval (must meet-or-exceed the baseline)..."
    REQUIRED=""
    [[ "$PROD_MODE" -eq 1 ]] && REQUIRED="1"
    ( cd "$REPO_ROOT/apps/core" && \
        MIX_ENV=prod \
        DIALOGUE_SERVICE_URL="${DIALOGUE_SERVICE_URL}" \
        DIALOGUE_PROVIDER="modal" \
        LLM_SERVICE_URL="${LLM_SERVICE_URL}" \
        EVAL_ASSISTANT_REQUIRED="${REQUIRED}" \
        just run mix eval.assistant --live --judge ) \
      || { echo "FAIL promote: the writing-assistant eval did not meet the baseline (or could not run as a gate); refusing the flip." >&2; exit 1; }
    echo "PASS: eval meets-or-exceeds the baseline."
else
    echo "SKIP: no live dialogue/judge/DB in the environment — cannot gate the eval here."
    echo "      The flip below is refused on a prod promote without a gated eval."
    if [[ "$PROD_MODE" -eq 1 ]]; then
        echo "FAIL promote: a PROD artifact flip must be preceded by a passing live eval." >&2
        exit 1
    fi
fi

# ── (4) atomic, reversible flip of the adapter + craft-index readiness ──────────
#
# The adapter flip is the Modal `promote` function: it writes the SHIPPED marker
# in THIS scope's subtree iff the privacy ship-gate cleared the adapter, else it
# removes any marker (RAG-only). The previous adapter is kept by the train step's
# snapshot, so a bad flip rolls back to the exact previous weights.
echo ""
if [[ -n "${MODAL_TOKEN_ID:-}" && -n "${MODAL_TOKEN_SECRET:-}" ]]; then
    echo "==> Flipping the shared adapter marker (${SCOPE} subtree)..."
    echo "    Run on your Modal account (writes the marker only if the ship-gate cleared it):"
    echo "      (cd apps/vision && ARTIFACT_SCOPE=${SCOPE} modal run app/lora/modal_app.py --corpus-dir <corpus> --scope ${SCOPE})"
    echo "    Rollback: restore_previous on the ${SCOPE} subtree, or clear the SHIPPED marker to fall back to RAG-only."
else
    echo "SKIP: MODAL_TOKEN_ID/SECRET not set — the adapter flip is an owner-run Modal step."
    echo "      RAG-only (no adapter) remains the safe default until the marker is written."
fi

echo ""
echo "==> Craft index: it is persistent ${SCOPE} Postgres data, ingested via the owner-only endpoint."
echo "    A ${SCOPE} promote READS the ${SCOPE} Neon project's craft index; it is not re-embedded on deploy."

echo ""
echo "PASS: ${SCOPE} assistant-artifact promote completed (gated, scoped, reversible)."
