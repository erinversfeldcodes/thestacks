#!/usr/bin/env bash
# The vision eval gate as its OWN deploy: score the branch's vision image
# against the committed baseline without holding the preview's E2E hostage.
#
# ⚖️ Lifted out of deploy-preview (2026-12-23) because the eval is the deploy
# job's whole wall-clock problem: 145 images of GPU inference under PREEMPTIBLE
# scheduling ran ~2h on a bad day and cancelled the job before Playwright ever
# started — twice. Fly/Neon are not touched here; the eval needs only a Modal
# deploy of the vision image, a Postgres with the migrated schema (the budget
# check reads `op.ai_spend`), and the committed `vision_baseline.json`.
#
# ⛔ THE GATE SEMANTICS ARE UNCHANGED WHERE THEY MATTER. deploy-stack.sh keeps
# its INLINE eval before the core rolls forward on prod/stack deploys — this
# script only replaces the PREVIEW path, where the core rolling against an
# unscored-but-identical image is acceptable because the merge still requires
# this job green. The verdict wording below is copied from deploy-stack.sh ON
# PURPOSE (regression vs broken-gate attribution, both REGRESSION spellings,
# here-string not pipe); if one copy learns something, carry it to the other.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

: "${MODAL_TOKEN_ID:?MODAL_TOKEN_ID is required}"
: "${MODAL_TOKEN_SECRET:?MODAL_TOKEN_SECRET is required}"
: "${VISION_HMAC_SECRET:?VISION_HMAC_SECRET is required}"
: "${DATABASE_URL:?DATABASE_URL is required (the budget check reads op.ai_spend)}"

MODAL_PYTHON="${MODAL_PYTHON:-python3}"
MODAL_APP="thestacks-vision-evalgate-${EVAL_SUFFIX:?EVAL_SUFFIX is required (run-unique app name)}"

cleanup() {
    # Scale-to-zero means a leaked app costs nothing, but the app LIST is how a
    # human audits what is live — stop the gate's app either way. `|| true` so
    # the trap can never overwrite the script's real exit status.
    # --yes: without a TTY `modal app stop` PROMPTS and aborts, and the
    # `|| true` here swallowed that abort — which is how two evalgate apps
    # outlived their runs before anyone noticed.
    MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
        "$MODAL_PYTHON" -m modal app stop --yes "${MODAL_APP}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> Deploying vision image for the eval gate (app: ${MODAL_APP})..."
_modal_deploy_once() {
    # The SAME lever flags deploy-stack.sh bakes into every deployed stack
    # (crop + robust barcode): the gate must score the image prod will run,
    # not the plain baseline the test roster uses.
    MODAL_APP_NAME="${MODAL_APP}" \
    VISION_CROP_ENABLED=1 VISION_CROP_MAX=4 VISION_BARCODE_ROBUST=1 \
    MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
        "$MODAL_PYTHON" -m modal deploy "${REPO_ROOT}/apps/vision/modal_app.py" 2>&1
}
if ! modal_deploy_output="$(_modal_deploy_once)"; then
    echo "    retry: Modal vision deploy failed once; retrying in 5s..."
    sleep 5
    if ! modal_deploy_output="$(_modal_deploy_once)"; then
        echo "$modal_deploy_output"
        echo "FAIL eval-gate: Modal vision deploy failed twice" >&2
        exit 1
    fi
fi
echo "$modal_deploy_output"

VISION_SERVICE_URL="$(MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
    "$MODAL_PYTHON" -c "
import modal
f = modal.Function.from_name('${MODAL_APP}', 'vision_api')
print(f.web_url)
" 2>/dev/null || true)"
if [[ -z "$VISION_SERVICE_URL" || "$VISION_SERVICE_URL" != http* ]]; then
    VISION_SERVICE_URL="$(python3 -c "
import re, sys
text = sys.stdin.read().replace('\n', '')
cleaned = re.sub(r'[│├└─🔨\s]+', '', text)
urls = re.findall(r'https://[^\s(]+\.modal\.run', cleaned)
print(urls[0] if urls else '')
" <<< "$modal_deploy_output" || true)"
    [[ -n "$VISION_SERVICE_URL" ]] && echo "    (URL from deploy output — SDK lookup was unavailable)"
fi
if [[ -z "$VISION_SERVICE_URL" ]]; then
    echo "FAIL eval-gate: could not determine the vision app URL" >&2
    exit 1
fi
echo "    VISION_SERVICE_URL: ${VISION_SERVICE_URL}"

echo "==> Warming the vision app (first GPU hit loads the model)..."
warm_ok=0
for _ in $(seq 1 30); do
    if curl -sf -m 30 -o /dev/null "${VISION_SERVICE_URL}/health"; then warm_ok=1; break; fi
    sleep 10
done
[[ "$warm_ok" -eq 1 ]] || { echo "FAIL eval-gate: /health never came up" >&2; exit 1; }

echo "==> Warming the GPU (one real inference loads the model BEFORE the concurrent batch)..."
# /health only proves the FRONT DOOR; the first /analyze still pays the model
# load, and under EVAL_VISION_CONCURRENCY=6 the whole first wave paid it at
# once — 3 of 145 calls timed out as "transport" and the eval rightly refused
# to grade a partial run (2026-12-24, run 51579398689). One warm inference,
# result irrelevant, failure non-fatal: it is a heater, not a gate.
warm_ts="$(date +%s)"
warm_sig="$(printf '%s' "${warm_ts}.POST./analyze" | openssl dgst -sha256 -hmac "${VISION_HMAC_SECRET}" -hex | awk '{print $NF}')"
warm_image="$(base64 < "${REPO_ROOT}/images/screenshot_image_reversed.jpg" | tr -d '\n')"
printf '{"image":"%s"}' "$warm_image" > /tmp/eval-gate-warm.json
curl -sf -m 420 -X POST "${VISION_SERVICE_URL}/analyze" \
    -H "Content-Type: application/json" \
    -H "X-Internal-Token: ${warm_ts}.${warm_sig}" \
    --data @/tmp/eval-gate-warm.json -o /dev/null \
    && echo "    GPU warm." || echo "    (warmup call did not complete — continuing; the eval will absorb the cold start)"
rm -f /tmp/eval-gate-warm.json

echo "==> Scoring the deployed vision model against the labelled corpus..."
EVAL_RC=0
EVAL_OUT="$(cd "$REPO_ROOT" && \
        env MIX_ENV=dev \
        DATABASE_URL="${DATABASE_URL}" \
        VISION_SERVICE_URL="${VISION_SERVICE_URL}" \
        VISION_HMAC_SECRET="${VISION_HMAC_SECRET}" \
        EVAL_VISION_REQUIRED=1 \
        EVAL_VISION_CONCURRENCY="${EVAL_VISION_CONCURRENCY:-6}" \
        mix eval.vision 2>&1)" || EVAL_RC=$?
printf '%s\n' "$EVAL_OUT"
if [[ "$EVAL_RC" -ne 0 ]]; then
    # Copied verdict attribution (see header): a regression and an eval that
    # never ran are DIFFERENT failures; here-string, both spellings, uppercase.
    if grep -qE "REGRESSION|REGRESSED" <<< "$EVAL_OUT"; then
        echo "FAIL eval-gate: vision model regressed against its recorded baseline" >&2
    else
        echo "FAIL eval-gate: the vision eval COULD NOT RUN (exit $EVAL_RC) — a broken gate, not a scored regression" >&2
    fi
    exit "$EVAL_RC"
fi
echo "PASS eval-gate: no stratum regressed against the recorded baseline"

echo "==> Scoring the E2E upload fixtures through the FULL cascade (identification, not reads)..."
# The read eval above proves the model can READ these images; the E2E then
# failed on IDENTIFICATION — resolution crowning the wrong work — which only
# eval.cascade judges. These five named cases are the exact images
# upload.spec.ts drives, so a pipeline that cannot identify them fails HERE,
# not after a full preview deploy. MIX_ENV=test is the cascade's requirement
# (the SQL sandbox leaves no rows behind); its DB rides the same service.
E2E_FIXTURE_CASES="barcode,not_a_book,mixed_text,reversed,reversed_cutoff"
(cd "$REPO_ROOT" && env MIX_ENV=test mix ecto.create --quiet     && env MIX_ENV=test mix ecto.migrate --quiet)
CASCADE_RC=0
(cd "$REPO_ROOT" &&         env MIX_ENV=test         VISION_SERVICE_URL="${VISION_SERVICE_URL}"         VISION_HMAC_SECRET="${VISION_HMAC_SECRET}"         EVAL_CASCADE_REQUIRED=1         mix eval.cascade --cases "${E2E_FIXTURE_CASES}") || CASCADE_RC=$?
if [[ "$CASCADE_RC" -ne 0 ]]; then
    # ⚖️ ATTRIBUTION before the verdict: identification depends on the live
    # Google Books quota (shared by CI, previews and local evals; resets
    # daily ~midnight Pacific). Exhausted, the resolver runs OL-only — doc
    # sets go thin and exactly this gate's cases degrade (measured: the
    # Idiot/Either-Or displacement). That red is HONEST (prod degrades the
    # same way that day) but it is an ENVIRONMENTAL failure, not this PR's —
    # so the log must say which one it is.
    gb_probe="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10         "https://www.googleapis.com/books/v1/volumes?q=isbn:9780156001311${GOOGLE_BOOKS_API_KEY:+&key=${GOOGLE_BOOKS_API_KEY}}")" || gb_probe="000"
    if [[ "$gb_probe" == "429" ]]; then
        echo "NOTE eval-gate: Google Books quota is EXHAUSTED (HTTP 429) — the failure above" >&2
        echo "     is likely environmental (OL-only doc sets), not this change. Re-run after" >&2
        echo "     the daily quota reset, or raise the quota in the Google console." >&2
    fi
    echo "FAIL eval-gate: an E2E upload fixture is NOT correctly identified by the full cascade" >&2
    exit "$CASCADE_RC"
fi
echo "PASS eval-gate: every E2E upload fixture identified correctly end-to-end"
