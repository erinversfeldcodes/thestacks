#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -f "$REPO_ROOT/.env" && -z "${CI:-}" ]]; then
    set -a; source "$REPO_ROOT/.env"; set +a
fi

export PATH="${HOME}/.local/bin:${PATH}"

# ⛔ READS THE VALUE, NOT THE PRESENCE — and the bug this replaces inverted a
# deploy. Four sites tested `SKIP_VISION` with `-n`/`-z`, so ANY non-empty value
# meant "skip": `SKIP_VISION=0`, the obvious way to write "do not skip", turned
# the skip ON and silently dropped the vision deploy. A flag whose natural
# off-switch is its on-switch is worse than no flag.
#
# ⚠️ An unrecognised value REFUSES rather than guessing. Defaulting it either way
# is how the original defect reads to whoever writes `SKIP_VISION=off`, and this
# runs during a deploy where the wrong guess is a missing service.
vision_skipped() {
    case "$(printf '%s' "${SKIP_VISION:-}" | tr '[:upper:]' '[:lower:]')" in
        1 | true | yes) return 0 ;;
        "" | 0 | false | no) return 1 ;;
        *)
            echo "FAIL deploy: SKIP_VISION is set to '${SKIP_VISION}', which is neither true nor false." >&2
            echo "       Use 1/true/yes to skip the vision deploy, or 0/false/no (or unset) to run it." >&2
            echo "       Refusing rather than guessing: the wrong guess here either spends on Modal" >&2
            echo "       unexpectedly or ships a stack with no vision service." >&2
            exit 1
            ;;
    esac
}

deploy_with_retry() {
    local name="$1"; shift
    if "$@"; then return 0; fi
    echo "    retry: ${name} failed once; retrying in 5s..."
    sleep 5
    if "$@"; then return 0; fi
    echo "FAIL deploy: ${name} failed twice; aborting" >&2
    return 1
}

neon_branch_id_by_name() {
    local project_id="$1"
    local branch_name="$2"
    local max_attempts=3
    local attempt=0
    local response curl_rc http_code body
    while (( attempt < max_attempts )); do
        attempt=$(( attempt + 1 ))
        response="$(curl -sS -w '\n%{http_code}' \
            -H "Authorization: Bearer ${NEON_STAGING_API_KEY}" \
            "https://console.neon.tech/api/v2/projects/${project_id}/branches")"
        curl_rc=$?
        http_code="${response##*$'\n'}"
        body="${response%$'\n'*}"

        if (( curl_rc != 0 )) || [[ "$http_code" == 429 || "$http_code" == 5?? ]]; then
            if (( attempt < max_attempts )); then
                sleep "$attempt"
                continue
            fi
            echo "FAIL deploy: Neon API call failed (HTTP ${http_code:-none} / curl rc ${curl_rc}) after ${attempt} attempts querying branches for project ${project_id}" >&2
            return 1
        fi

        if [[ "$http_code" != 2?? ]]; then
            echo "FAIL deploy: Neon API call failed (HTTP ${http_code} / curl rc ${curl_rc}) querying branches for project ${project_id}" >&2
            return 1
        fi

        printf '%s' "$body" | python3 -c '
import json, sys
target = sys.argv[1]
branches = json.load(sys.stdin).get("branches", [])
match = [b["id"] for b in branches if b.get("name") == target]
print(match[0] if match else "")
' "$branch_name"
        return 0
    done
    echo "FAIL deploy: Neon API call exhausted retries querying branches for project ${project_id}" >&2
    return 1
}

ensure_fly_app() {
    fly apps create "$1" 2>&1 | grep -v "^Error" || true
}

fly_machine_ids() {
    fly machines list --app "$1" --json 2>/dev/null \
        | python3 -c "
import json,sys
for m in json.load(sys.stdin):
    print(m['id'])
" 2>/dev/null || true
}

fly_machine_started_id() {
    fly machines list --app "$1" --json 2>/dev/null \
        | python3 -c "
import json,sys
machines = json.load(sys.stdin)
started = [m for m in machines if m.get('state') == 'started']
print(started[0]['id'] if started else '')
" 2>/dev/null || true
}

wait_for_fly_checks() {
    local app="$1"
    local timeout="${2:-90}"
    local deadline=$(( $(date +%s) + timeout ))
    while [[ $(date +%s) -lt $deadline ]]; do
        if fly status --app "$app" --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
machines = data.get("Machines") or data.get("machines") or []
healthy = False
for m in machines:
    state = m.get("state", "")
    checks = m.get("checks") or []
    if state == "started" and checks and all(
        (c.get("status") or "").lower() == "passing" for c in checks
    ):
        healthy = True
        break
sys.exit(0 if healthy else 1)
' 2>/dev/null; then
            return 0
        fi
        sleep 5
    done
    return 1
}

if [[ -z "${FLY_API_TOKEN:-}" ]]; then
    echo "SKIP: FLY_API_TOKEN not set — skipping deploy."
    exit 0
fi

if ! command -v fly &>/dev/null; then
    echo "SKIP: flyctl not installed (brew install flyctl)"
    exit 0
fi

BRANCH=""
PROD_MODE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --branch) BRANCH="$2"; shift 2 ;;
        --production) PROD_MODE=1; shift ;;
        *) shift ;;
    esac
done

if [[ -z "$BRANCH" ]]; then
    BRANCH="${GITHUB_HEAD_REF:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "preview")}"
fi

# Shared derivation (C): honours the optional PREVIEW_SUFFIX env
# var so CI runs get run-unique names that can't collide with local `just ci`
# previews of the same branch. Behaviour is byte-identical to the old inline
# derivation when PREVIEW_SUFFIX is unset.
# shellcheck source=scripts/lib/preview-names.sh
source "${REPO_ROOT}/scripts/lib/preview-names.sh"
derive_preview_names "$BRANCH"
SANITISED="${PREVIEW_COMPONENT}"

if [[ "$PROD_MODE" -eq 1 ]]; then
    CORE_APP="${CORE_APP:-thestacks-core}"
    MODAL_APP="${MODAL_APP:-thestacks-vision}"
    DIALOGUE_APP="${DIALOGUE_APP:-stacks-dialogue}"
    LLM_APP="${LLM_APP:-stacks-llm}"
    # The shared LoRA adapter lives under a per-scope subtree of the shared Modal
    # volume. Prod serves ONLY the prod subtree, so a preview-built adapter can
    # never reach prod. This is passed to the dialogue deploy below; the serve
    # code resolves `/adapters/prod/shared` from it.
    ARTIFACT_SCOPE="prod"
    # The dialogue base model is HF-gated; the prod deploy bakes it with the prod token.
    HF_TOKEN_FOR_MODAL="${HUGGING_FACE_PROD:-}"
    PHX_HOST_VALUE="${PROD_PHX_HOST:-readinginthestacks.com}"
    NEON_STAGING_API_KEY=""
    STACKS_E2E_TEST_HELPERS=""
    # Age-gating ships DARK in production: the enforcement + verification
    # machinery is built and tested but inert until a real age-verification provider
    # (Smile ID / Yoti / Sumsub) is integrated. Force the flag empty here so no stale
    # shell/.env export can promote it onto the prod app — production must launch with
    # age-gating invisible and inert.
    AGE_GATING_ENABLED=""
    # ⛔ Pinned empty on BOTH branches, which is the lesson the paragraph above
    # records rather than a new one. Production takes its backend from its own
    # R2_* secrets; a stale `STORAGE_BACKEND=local` exported in a deploying
    # shell would otherwise put production's reader photos on a container
    # filesystem, and `UPLOAD_DIR` would make that choice pass its own check.
    STORAGE_BACKEND=""
    UPLOAD_DIR=""
    # Invite-only registration is the LAUNCH posture, so unlike the dark flags
    # above this is set ON rather than forced empty — but it is set HERE, which
    # is the point. Every other posture flag is pinned on BOTH branches, and
    # this one was pinned only on the preview branch, so the staging line's
    # `${VAR:+...}` expansion dropped it entirely whenever the variable was
    # unset: fly was told nothing, and the prod app kept whatever was last
    # staged. The flag's state became a function of deploy history rather than
    # of this script, in both directions — a clean shell could leave
    # registration OPEN, and a stale .env export could promote closed beta.
    #
    # Reading this branch now tells you the flag's production value. When the
    # closed beta is lifted this line becomes `""` and the lift is a reviewable
    # diff rather than an environment change nobody can see.
    INVITE_ONLY_REGISTRATION="true"
    RATE_LIMIT_PUBLIC=""
    RATE_LIMIT_E2E_HELPER=""
    RATE_LIMIT_AUTH=""
    SMOKE_TESTS_ENABLED=""
    echo "==> Deploy stack in PRODUCTION mode"
else
    if [[ -z "${NEON_STAGING_PROJECT_ID:-}" ]]; then
        echo "SKIP: NEON_STAGING_PROJECT_ID not set — skipping preview deploy."
        exit 0
    fi
    CORE_APP="${PREVIEW_CORE_APP}"
    MODAL_APP="${PREVIEW_MODAL_APP}"
    # Per-preview dialogue app, so a preview deploy gets its own scale-to-zero
    # dialogue model rather than overwriting the shared production one — the same
    # isolation `PREVIEW_MODAL_APP` gives the vision app.
    DIALOGUE_APP="stacks-dialogue-${PREVIEW_COMPONENT}"
    LLM_APP="stacks-llm-${PREVIEW_COMPONENT}"
    # A preview trains/serves its adapter ONLY under the preview subtree of the
    # shared volume, so it can never overwrite or be read as the prod adapter.
    ARTIFACT_SCOPE="preview"
    # The dialogue base model is HF-gated; a preview bakes it with the preview token.
    HF_TOKEN_FOR_MODAL="${HUGGING_FACE_PREVIEW:-}"
    STACKS_E2E_TEST_HELPERS="1"
    AGE_GATING_ENABLED="true"
    INVITE_ONLY_REGISTRATION="true"

    # ⛔ A PREVIEW MUST NEVER SHARE PRODUCTION'S OBJECT STORAGE BUCKET.
    #
    # The R2_* forwarding below is unconditional on presence, so sourcing .env
    # before a preview deploy hands the preview production's credentials AND
    # production's bucket name. Nothing had noticed because the one live
    # preview predates that forwarding and had no storage secrets at all — it
    # was silently writing to the container filesystem instead.
    #
    # So the bucket is overridden here rather than inherited. R2_PREVIEW_BUCKET_NAME
    # upgrades a preview to real object storage; without it the preview uses
    # local storage DELIBERATELY, which is the only other honest option.
    if [ -n "${R2_PREVIEW_BUCKET_NAME:-}" ]; then
        R2_BUCKET_NAME="${R2_PREVIEW_BUCKET_NAME}"
    else
        # ⚠️ /app/uploads is NOT durable: deploy/fly.core.toml mounts no volume,
        # and preview machines stop when idle. So preview uploads survive within
        # a drive and not across a restart. That is a STATED limitation, not a
        # hidden one — which is the whole difference from what this replaced.
        # It also means a deployed stack still has not exercised the R2 backend;
        # set R2_PREVIEW_BUCKET_NAME to a preview-only bucket to do that.
        R2_ACCOUNT_ID=""
        R2_ACCESS_KEY_ID=""
        R2_SECRET_ACCESS_KEY=""
        R2_BUCKET_NAME=""
        STORAGE_BACKEND="local"
        UPLOAD_DIR="/app/uploads"
    fi
    RATE_LIMIT_PUBLIC="5000"
    RATE_LIMIT_E2E_HELPER="5000"
    # The :auth ceiling serves two masters on a preview, and the number lives
    # between them. It must sit ABOVE the suite's organic burst: the whole E2E
    # run arrives from ONE runner IP, and its fast opening specs are mostly
    # register/login — under prod's 60/60s they exhausted the budget inside
    # the first minute and every later form login 429'd until the window
    # drained. And it must sit WITHIN reach of the rate-limit spec's flood:
    # that spec is the only E2E proof the bucket limits at all, and at a
    # ceiling of 5000 it could never see a 429 — brute-force protection
    # unprovable by construction. 200 clears the burst (~100/min peak) with
    # 2x headroom.
    #
    # ⛔ "FLOODABLE IN ~30s BY THE SPEC, WHICH RUNS SERIALLY" USED TO STAND
    # HERE AND WAS FALSE, which is how a reachable-looking ceiling became
    # unreachable. A serial flood measured 3.0 req/s against this preview
    # (210 attempts in 70s), because each failed login costs an Argon2 hash
    # through ArgonPool's two workers and a serial client leaves one idle. 200
    # per 60s needs 3.34/s sustained, so the sliding window dropped entries
    # faster than the flood added them and the spec reported brute-force
    # protection ABSENT about a bucket it could not reach. The number was
    # checked against the suite's burst and merely asserted against the flood.
    #
    # ⚖️ The spec now floods concurrently and MEASURES whether it reached the
    # ceiling, so this ceiling is held honest from the other side: raising it
    # again produces "this probe never reached the ceiling" with the arithmetic,
    # not a security verdict. The spec reads the value via E2E_AUTH_RATE_LIMIT
    # (handed over below) so the two cannot drift apart. Prod keeps the config
    # default of 60, which a serial client reaches comfortably.
    RATE_LIMIT_AUTH="200"
    # Hand the ceiling to the E2E step. ⛔ Through a file rather than
    # `$GITHUB_ENV`, which exists only inside a GitHub Actions job — and this
    # project's integration gate is `just ci`, which deploys this same stack
    # with no such variable. The library carries what that cost.
    # shellcheck source=scripts/lib/e2e-handoff.sh
    source "${REPO_ROOT}/scripts/lib/e2e-handoff.sh"
    e2e_handoff_reset
    e2e_handoff_write E2E_AUTH_RATE_LIMIT "${RATE_LIMIT_AUTH}"
    SMOKE_TESTS_ENABLED="true"
    echo "==> Deploy stack for branch: ${BRANCH}"

    if [[ "${STACKS_SKIP_RESOLVER_PREFLIGHT:-0}" != "1" ]]; then
        echo ""
        echo "==> Preflight: external resolver health (OL required, GB advisory)..."
        if ! bash "${REPO_ROOT}/scripts/preflight-resolver-health.sh"; then
            echo "FAIL deploy: Open Library is unreachable — the E2E vision suite cannot pass; aborting before burning a deploy cycle." >&2
            echo "    Override for manual inspection deploys: STACKS_SKIP_RESOLVER_PREFLIGHT=1" >&2
            exit 1
        fi
    fi
fi
VISION_SERVICE_URL=""
DIALOGUE_SERVICE_URL=""
LLM_SERVICE_URL=""
NEON_BRANCH_NAME=""

echo "    Core app:    ${CORE_APP}"
echo "    Modal app:   ${MODAL_APP}"

if [[ -n "${NEON_STAGING_API_KEY:-}" ]]; then
    echo ""
    echo "==> Creating Neon DB branch for preview..."

    NEON_PARENT_BRANCH="${NEON_PARENT_BRANCH:-staging}"
    echo "    Parent branch: ${NEON_PARENT_BRANCH}"
    NEON_PARENT_BRANCH_ID="$(neon_branch_id_by_name "${NEON_STAGING_PROJECT_ID}" "${NEON_PARENT_BRANCH}")" || exit 1

    if [[ -z "$NEON_PARENT_BRANCH_ID" ]]; then
        echo "FAIL deploy: Neon parent branch '${NEON_PARENT_BRANCH}' not found in project ${NEON_STAGING_PROJECT_ID}" >&2
        exit 1
    fi
    echo "    Parent branch ID: ${NEON_PARENT_BRANCH_ID}"

    if ! stale_id="$(neon_branch_id_by_name "${NEON_STAGING_PROJECT_ID}" "${PREVIEW_NEON_BRANCH}")"; then
        echo "    WARNING: stale-branch lookup for ${PREVIEW_NEON_BRANCH} failed (see Neon API error above); skipping stale cleanup and continuing." >&2
        stale_id=""
    fi
    if [[ -n "$stale_id" ]]; then
        echo "    Deleting stale branch ${PREVIEW_NEON_BRANCH}..."
        curl -sL -X DELETE \
            -H "Authorization: Bearer ${NEON_STAGING_API_KEY}" \
            "https://console.neon.tech/api/v2/projects/${NEON_STAGING_PROJECT_ID}/branches/${stale_id}" > /dev/null
    fi

    neon_response="$(curl -sL -X POST \
        -H "Authorization: Bearer ${NEON_STAGING_API_KEY}" \
        -H "Content-Type: application/json" \
        -d "{\"branch\": {\"name\": \"${PREVIEW_NEON_BRANCH}\", \"parent_id\": \"${NEON_PARENT_BRANCH_ID}\"}, \"endpoints\": [{\"type\": \"read_write\"}]}" \
        "https://console.neon.tech/api/v2/projects/${NEON_STAGING_PROJECT_ID}/branches?include_passwords=true")"

    NEON_CONNECTION_URI="$(echo "$neon_response" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['connection_uris'][0]['connection_uri'])" 2>/dev/null || true)"
    neon_branch_name="$(echo "$neon_response" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['branch']['name'])" 2>/dev/null || true)"

    if [[ "$neon_branch_name" != "${PREVIEW_NEON_BRANCH}" ]]; then
        echo "FAIL deploy: Neon branch creation failed" >&2
        # `echo … | head -5` under `set -euo pipefail` aborts the script here:
        # head ALWAYS closes early, so echo takes SIGPIPE and the pipeline
        # returns 141 — losing the diagnostic this line exists to print, on the
        # one path that most needs it. Truncate without a pipe.
        printf '%s\n' "${neon_response:0:2000}" >&2
        exit 1
    fi
    NEON_BRANCH_NAME="${PREVIEW_NEON_BRANCH}"
    echo "    Neon branch created: ${NEON_BRANCH_NAME}"

    # ⛔ FALL BACK TO THE DEDICATED ENDPOINT WHEN THE CREATE RESPONSE OMITS THE
    # URI. `POST /branches?include_passwords=true` usually returns
    # `connection_uris`, but not always — a 2026-11-11 local run created the
    # branch successfully and returned none, and the `|| true` above turned that
    # into an empty string. Everything downstream then degraded QUIETLY: the
    # self-migration skipped, the preview silently kept staging's schema, and
    # the eval received an empty DATABASE_URL.
    #
    # ⚖️ `GET /connection_uri` asks the one question we actually need and is
    # already how `reseed-staging.yml` resolves staging, so this is the project's
    # existing answer rather than a new mechanism.
    if [[ -z "$NEON_CONNECTION_URI" ]]; then
        echo "    No URI in the create response; asking for one directly..."
        neon_branch_id="$(printf '%s' "$neon_response" | python3 -c "import json,sys; print(json.load(sys.stdin)['branch']['id'])" 2>/dev/null || true)"
        if [[ -n "$neon_branch_id" ]]; then
            NEON_CONNECTION_URI="$(curl -sfL \
                -H "Authorization: Bearer ${NEON_STAGING_API_KEY}" \
                "https://console.neon.tech/api/v2/projects/${NEON_STAGING_PROJECT_ID}/connection_uri?branch_id=${neon_branch_id}&database_name=neondb&role_name=neondb_owner" \
                | python3 -c "import json,sys; print(json.load(sys.stdin).get('uri',''))" 2>/dev/null || true)"
            if [[ -n "$NEON_CONNECTION_URI" ]]; then
                echo "    Resolved a connection URI for ${neon_branch_id}."
            fi
        fi
    fi

    if [[ -n "$NEON_CONNECTION_URI" ]]; then
        if command -v psql > /dev/null 2>&1; then
            echo "    Waking the branch compute before migrations run..."
            neon_awake=0
            for attempt in 1 2 3 4 5 6 7 8 9 10; do
                if psql "$NEON_CONNECTION_URI" -tAc 'select 1' > /dev/null 2>&1; then
                    echo "    Branch is awake (attempt ${attempt})."
                    neon_awake=1
                    break
                fi
                sleep 3
            done
            if [[ "$neon_awake" -eq 0 ]]; then
                echo "    WARNING: branch did not answer in ~30s; migrations may race its cold start."
            fi
        else
            echo "    WARNING: psql not found, skipping branch warm-up."
        fi
    fi
    if [[ -n "$NEON_CONNECTION_URI" ]]; then
        echo "    Connection URI obtained."
    else
        echo "    WARNING: no connection URI returned."
    fi
else
    if [[ "$PROD_MODE" -eq 1 ]]; then
        echo "    No Neon branch creation in production mode (DATABASE_URL is composed upstream)."
    else
        echo "SKIP: NEON_STAGING_API_KEY not set — skipping Neon branch creation."
    fi
    NEON_CONNECTION_URI=""
fi

# The Ecto schemas are generated HERE, before anything compiles the core app
# on this machine — and the vision eval below does exactly that, by running
# `mix eval.vision` against the checkout. They used to be generated further
# down, after the eval, so the eval compiled a tree with no
# `Stacks.Accounts.User` and died as "COULD NOT RUN". The preview workflow
# happened to pre-generate them in its own step, which hid the ordering from
# every PR; the production workflow did not, and the first prod deploy of that
# script ordering rolled back. The script owns its own prerequisite now, so no
# caller has to know.
echo ""
echo "==> Generating Ecto schemas from proto..."
bash "$REPO_ROOT/scripts/gen-ecto-proto.sh" \
    || { echo "FAIL deploy: gen-ecto-proto.sh failed"; exit 1; }
python3 "$REPO_ROOT/scripts/gen_python_proto.py" --language elixir \
    || { echo "FAIL deploy: gen_python_proto.py --language elixir failed"; exit 1; }
if [[ ! -d "$REPO_ROOT/apps/core/lib/stacks/gen" ]] || [[ -z "$(ls -A "$REPO_ROOT/apps/core/lib/stacks/gen" 2>/dev/null)" ]]; then
    echo "FAIL deploy: apps/core/lib/stacks/gen/ is empty after generation"; exit 1
fi
echo "    Ecto schemas generated to apps/core/lib/stacks/gen/"

# no secret — and the fallback keeps the stack byte-identical to before.
# ⛔ A PREVIEW MUST NOT BORROW PRODUCTION'S ROLE PASSWORD. Staging and prod are
# separate Neon projects, so their `stacks_app` passwords need not match — yet
# both read one variable, which made the preview and prod credentials the same
# fact. Rotating staging therefore meant rotating prod's running connections,
# and a mismatch presented as a preview whose machine reported `started` while
# every query failed `28P01`, surfacing to the deploy as `flyctl` giving up on a
# health check that was never going to pass.
#
# ⚖️ So a preview prefers STACKS_APP_DB_PASSWORD_PREVIEW and only falls back to
# the shared one, which keeps every existing deployment working unchanged while
# letting staging's roles be rotated without touching production.
if [[ "${PROD_MODE}" != 1 && -n "${STACKS_APP_DB_PASSWORD_PREVIEW:-}" ]]; then
    STACKS_APP_DB_PASSWORD="${STACKS_APP_DB_PASSWORD_PREVIEW}"
    echo "==> Using the preview-specific app role password (production's is untouched)"
fi
if [[ "${PROD_MODE}" != 1 && -n "${STACKS_DBT_DB_PASSWORD_PREVIEW:-}" ]]; then
    STACKS_DBT_DB_PASSWORD="${STACKS_DBT_DB_PASSWORD_PREVIEW}"
fi

# ── Apply THIS branch's migrations to the preview's own Neon branch ──────────
#
# ⛔ A PREVIEW USED TO INHERIT ITS SCHEMA AND NEVER ADVANCE IT, which made every
# preview a representation of STAGING rather than of post-merge production. The
# branch is a copy-on-write clone of `staging`, so it starts at whatever
# migrations staging has applied; nothing here moved it forward, and the only
# thing that ever did was `release_command` -> `Stacks.Release.deploy()` during
# the core deploy — after every gate that reads the schema.
#
# ⚖️ Migrating here is what makes a preview an accurate rehearsal of the merge:
# the data shape a reader exercises is the one `main` will have, and a migration
# that fails against real cloned data fails HERE, before anything is deployed,
# which is the whole value of cutting the branch from staging in the first
# place.
#
# ⚠️ It runs in `MIX_ENV=prod` with `DATABASE_URL` pointed at the branch,
# because `config/runtime.exs` reads `DATABASE_URL` only in `:prod` — in dev it
# would silently use the hardcoded local `stacks_dev` and migrate a developer's
# machine instead of the preview. This is also the earliest point the app can
# compile: the generated schemas above are its prerequisite.
# ⛔ DEFINED UNCONDITIONALLY, BECAUSE A CONSUMER OUTSIDE THE BLOCK READS IT.
# This array was first declared inside the preview-only `if` below while the
# vision eval further down also expands it. Under this script's `set -u` that
# is an unbound-variable abort on the PRODUCTION path, where the `if` never
# runs — a break in the one mode CI never exercises.
#
# ⚠️ So it is built here for every mode and merely USED where it applies.
# DATABASE_URL falls back to the ambient value — see the note on that entry; an
# EMPTY default displaced production's own DATABASE_URL and sent the eval to
# localhost, which is the defect this array's earlier comment claimed could not
# happen.
preview_mix_env=(
    "MIX_ENV=prod"
    # ⚠️ GUARDED NOW THAT IT IS OUTSIDE THE if. The `[[ -n ${NEON_CONNECTION_URI:-} ]]`
    # test below is what used to make a bare expansion safe here; hoisting the
    # array above that test removed the guarantee, and `set -u` would abort the
    # production deploy on the unset variable.
    # ⛔ FALL BACK TO AN AMBIENT DATABASE_URL, OR THIS BREAKS PRODUCTION. In
    # PROD_MODE there is no Neon branch, so `NEON_CONNECTION_URI` is "" — and a
    # bare `${NEON_CONNECTION_URI:-}` then OVERRODE the real DATABASE_URL that
    # `deploy-production.yml` exports into GITHUB_ENV before calling this script.
    # Ecto parses "" as no options and Postgrex falls back to localhost, so
    # production's own vision eval could not read `op.ai_spend` — and under
    # EVAL_VISION_REQUIRED=1 a non-run is a hard exit 1.
    #
    # ⚠️ The comment on this array previously said "DATABASE_URL is empty in prod
    # mode, which leaves the eval exactly as it was". That was false twice: the
    # empty value DISPLACED a working one, and MIX_ENV went from dev to prod on
    # the same path. Both only bite in the one mode CI never exercises.
    "DATABASE_URL=${NEON_CONNECTION_URI:-${DATABASE_URL:-}}"
    "SECRET_KEY_BASE=${SECRET_KEY_BASE:-}"
    "GUARDIAN_SECRET_KEY=${GUARDIAN_SECRET_KEY:-}"
    "RESEND_API_KEY=${RESEND_API_KEY:-}"
    "VISION_SERVICE_URL=${VISION_SERVICE_URL:-http://vision.invalid}"
    # ⚠️ These two raise in EVERY env, not only :prod — runtime.exs raises
    # for them before the prod block. They were missing from the first
    # version of this array because it was enumerated from the prod block
    # alone, and CLOAK_KEY would have been this block's next failure.
    "CLOAK_KEY=${CLOAK_KEY:-}"
    "VISION_HMAC_SECRET=${VISION_HMAC_SECRET:-}"
    # ⛔ THE DB ROLE PASSWORDS, OR THE ROLES ARE CREATED UNUSABLE. The role
    # migration takes a `nil` password to mean "create it NOLOGIN", which is
    # correct for a machine that has no secrets — but a migration runs ONCE.
    # Applying it here without these two recorded it as done, so the proper run
    # during the release's own migrate skipped it, and the app then failed with
    # `28P01 invalid_password ... for user 'stacks_app'` against roles left
    # rolcanlogin=false, rolpassword=null.
    #
    # ⚠️ This is the cost of migrating earlier than the release does: every
    # variable a migration READS has to be here, not just the ones the runtime
    # config demands to boot. The two are different lists.
    "STACKS_APP_DB_PASSWORD=${STACKS_APP_DB_PASSWORD:-}"
    "STACKS_DBT_DB_PASSWORD=${STACKS_DBT_DB_PASSWORD:-}"
    "STORAGE_BACKEND=local"
    "UPLOAD_DIR=/tmp/preview-migrate-uploads"
)

if [[ "${PROD_MODE}" != 1 ]] && [[ -n "${NEON_CONNECTION_URI:-}" ]]; then
    echo ""
    echo "==> Applying this branch's migrations to the preview Neon branch..."
    # ⛔ EVERY VARIABLE PROD RUNTIME CONFIG DEMANDS, SUPPLIED EXPLICITLY.
    # `MIX_ENV=prod` buys the only env whose runtime config reads DATABASE_URL,
    # and it also buys that config's whole production surface: five required
    # variables plus a storage decision. Inheriting them from the job
    # environment does not work — the first run of this block raised
    # "No object storage is configured for a deployed build" with all four R2
    # secrets present at job level — so they are named here rather than hoped
    # for.
    #
    # ⚖️ Storage is declared LOCAL because a migration writes no objects. That
    # is the truthful answer and it also removes the dependency rather than
    # satisfying it: pointing a schema migration at production object storage
    # would hand it credentials it has no use for. VISION_SERVICE_URL is a
    # placeholder for the same reason — prod config requires it to exist, and
    # a migration never calls vision. Both are deliberate statements, which is
    # exactly what `Stacks.Storage.Selection` exists to insist on.
    #
    # ⚠️ Enumerated from `config/runtime.exs`'s prod block rather than
    # discovered one failed run at a time. VISION_SERVICE_URL was absent from
    # the job environment too, so it would have been the next failure.
    if ! (cd "$REPO_ROOT/apps/core" && \
            env "${preview_mix_env[@]}" mix deps.get --only prod >/dev/null && \
            env "${preview_mix_env[@]}" mix compile >/dev/null && \
            { echo "    Re-warming the Neon branch immediately before migrate (it cools during the prod compile above)..."; for _w in 1 2 3 4 5 6 7 8 9 10; do psql "$NEON_CONNECTION_URI" -tAc 'select 1' >/dev/null 2>&1 && break; sleep 3; done; } && \
            env "${preview_mix_env[@]}" mix ecto.migrate); then
        # ⬛ A FAILURE HERE IS THE GATE DOING ITS JOB, not an inconvenience: a
        # migration that cannot apply to cloned staging data is a migration
        # that will not apply to production either. Reporting it as a deploy
        # failure before anything ships is the outcome this block exists for.
        echo "FAIL deploy: the preview's migrations did not apply to its own Neon branch." >&2
        echo "  This is what a merge to main would do to production data. Fix the migration" >&2
        echo "  rather than the preview." >&2
        exit 1
    fi
    echo "PASS deploy: preview branch migrated — its schema is now what main would have"
elif [[ "${PROD_MODE}" != 1 ]]; then
    echo "WARN: no Neon connection URI, so the preview keeps staging's schema and any"
    echo "      gate that reads a newer table will fail rather than being misled."
fi

if [[ "${PROD_MODE}" == 1 ]]; then
    echo ""
    echo "==> Running prod migrations (before the eval gate and the image cutover)..."
    # ⛔ THIS RUNS BEFORE THE VISION-EVAL GATE ON PURPOSE. The gate boots the app
    # against production's own DATABASE_URL, and the budget guard on every vision
    # call reads `op.ai_spend` — a table whose migration may ship in this same
    # deploy. When this block ran after the gate, the gate ran one release's code
    # against the previous release's schema, and the first table that bit
    # (`op.ai_spend`) killed the whole prod deploy as "the eval COULD NOT RUN".
    # The preview path above migrates its branch before the same gate for the
    # same reason. The workflow captures the pre-migrate LSN before this script
    # starts, so a rollback can still restore the database to its pre-deploy
    # state; the migrations themselves are additive-only, so the old image keeps
    # serving correctly against the migrated schema if anything later fails.
    if [[ -z "${DATABASE_URL:-}" ]]; then
        echo "FAIL deploy: DATABASE_URL is required for prod migrate (compose it before invoking deploy-stack.sh --production)"
        exit 1
    fi

    # ── Warm up the Neon compute before migrating ──────────────────────────────
    # Prod runs on Neon with autosuspend. The codegen + compiles above take long
    # enough for the compute (last woken by the workflow's capture-LSN step) to
    # scale to zero. `mix ecto.migrate`'s pool then can't establish a connection
    # before its ~5s checkout timeout and the migration aborts with
    # `DBConnection.ConnectionError: connection not available ... dropped from
    # queue` (run 29206609072). A cold Neon compute takes a few seconds to wake
    # on first connect, so poll `SELECT 1` with backoff until it answers — this
    # wakes the compute and confirms connectivity before the heavier migrate.
    if command -v psql &>/dev/null; then
        echo "==> Warming up Neon compute (poll SELECT 1, up to 60s)..."
        _warm_ok=0
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
            if psql "$DATABASE_URL" -q -t -A -c "SELECT 1" >/dev/null 2>&1; then
                echo "    Neon compute responded on attempt ${attempt}"
                _warm_ok=1
                break
            fi
            echo "    attempt ${attempt}: compute not ready yet, retrying in 6s..."
            sleep 6
        done
        if [[ "${_warm_ok}" != 1 ]]; then
            echo "FAIL deploy: Neon compute did not accept a connection within ~60s — aborting before migrate (old image still serving traffic)"
            exit 1
        fi
    else
        echo "WARN: psql not found — skipping Neon warmup (migrate may hit a cold-start connection timeout)"
    fi

    if ! (cd "$REPO_ROOT/apps/core" && \
            MIX_ENV=prod mix deps.get --only prod && \
            MIX_ENV=prod mix compile && \
            MIX_ENV=prod mix stacks.data.correct --apply && \
            MIX_ENV=prod mix ecto.migrate); then
        echo "FAIL deploy: prod data correction or migration failed — old image still serving traffic"
        exit 1
    fi
    echo "PASS deploy: prod migrations applied"
fi

if ! vision_skipped && [[ -n "${MODAL_TOKEN_ID:-}" ]] && [[ -n "${MODAL_TOKEN_SECRET:-}" ]]; then
    MODAL_PYTHON=""
    if [[ -x "${REPO_ROOT}/apps/vision/.venv/bin/python3" ]] \
        && "${REPO_ROOT}/apps/vision/.venv/bin/python3" -c "import modal" 2>/dev/null; then
        MODAL_PYTHON="${REPO_ROOT}/apps/vision/.venv/bin/python3"
    elif command -v python3 &>/dev/null && python3 -c "import modal" 2>/dev/null; then
        MODAL_PYTHON="$(command -v python3)"
    fi

    if [[ -z "$MODAL_PYTHON" ]]; then
        echo "FAIL deploy: no python with the 'modal' SDK importable" >&2
        echo "    Local dev: run ./setup.sh to populate apps/vision/.venv" >&2
        echo "    CI: the workflow should \`pip install modal\` before invoking this script" >&2
        exit 1
    fi

    # Fail fast on a missing Hugging Face token BEFORE anything is deployed. The
    # dialogue base model (deployed below, in this same block) is HF-gated and
    # cannot be baked without it. Checked here — ahead of the vision deploy and
    # the secret sync — so a missing token aborts the whole stack deploy rather
    # than leaving vision up with dialogue never deployed (a half-up stack).
    if [[ -z "${HF_TOKEN_FOR_MODAL:-}" ]]; then
        echo "FAIL deploy: no Hugging Face token (HUGGING_FACE_PREVIEW/PROD) in the environment — the gated dialogue base model cannot be baked" >&2
        exit 1
    fi

    echo ""
    echo "==> Syncing Modal secret 'thestacks-vision'..."
    MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
        "$MODAL_PYTHON" -m modal secret create thestacks-vision \
            "VISION_HMAC_SECRET=${VISION_HMAC_SECRET:-}" \
            "MODAL_TOKEN_ID=${MODAL_TOKEN_ID}" \
            "MODAL_TOKEN_SECRET=${MODAL_TOKEN_SECRET}" \
            --force 2>&1 || { echo "FAIL deploy: Modal secret sync failed"; exit 1; }

    echo ""
    echo "==> Deploying vision service to Modal (app: ${MODAL_APP})..."
    _modal_deploy_once() {
        # The two eval-gated title-extraction levers, enabled for every deployed
        # stack: +1 multi_book via per-spine detect-and-crop, +1 hostile_barcode
        # via the robust (zxing-cpp + enhancement) decoder, zero regressions on
        # the 145-image corpus. Both default OFF in modal_app.py so experiments
        # and the test roster stay on the plain baseline; a deployed stack opts
        # in here. VISION_CROP_MAX=4 is the cap the gate measured.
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
            echo "FAIL deploy: Modal vision deploy failed twice; aborting before core" >&2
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
        if [[ -n "$VISION_SERVICE_URL" ]]; then
            echo "    (URL from deploy output — SDK lookup was unavailable)"
        fi
    fi
    if [[ -z "$VISION_SERVICE_URL" ]]; then
        echo "FAIL deploy: could not retrieve Modal vision service URL via SDK" >&2
        exit 1
    fi
    echo "    Vision URL: ${VISION_SERVICE_URL}"
    echo "PASS deploy: vision service deployed to Modal"

    # The dialogue model (writing-assistant replies) is a second Modal app in the
    # same vision tree. It deploys alongside vision and under the same guard: if
    # the vision block is skipped, this never runs and DIALOGUE_SERVICE_URL stays
    # empty, so the core is never told to route to a dialogue service that is not
    # there. The DIALOGUE_APP_NAME env isolates a preview's app from production's,
    # the same way MODAL_APP_NAME isolates vision.
    echo ""
    echo "==> Deploying dialogue service to Modal (app: ${DIALOGUE_APP})..."
    _modal_deploy_dialogue_once() {
        DIALOGUE_APP_NAME="${DIALOGUE_APP}" \
        ARTIFACT_SCOPE="${ARTIFACT_SCOPE}" \
        HF_TOKEN="${HF_TOKEN_FOR_MODAL}" \
        MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
            "$MODAL_PYTHON" -m modal deploy "${REPO_ROOT}/apps/vision/app/dialogue/serve.py" 2>&1
    }
    if ! dialogue_deploy_output="$(_modal_deploy_dialogue_once)"; then
        echo "    retry: Modal dialogue deploy failed once; retrying in 5s..."
        sleep 5
        if ! dialogue_deploy_output="$(_modal_deploy_dialogue_once)"; then
            echo "$dialogue_deploy_output"
            echo "FAIL deploy: Modal dialogue deploy failed twice; aborting before core" >&2
            exit 1
        fi
    fi
    echo "$dialogue_deploy_output"

    DIALOGUE_SERVICE_URL="$(MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
        "$MODAL_PYTHON" -c "
import modal
f = modal.Function.from_name('${DIALOGUE_APP}', 'dialogue_api')
print(f.web_url)
" 2>/dev/null || true)"

    # Same fallback as vision: modal 1.6.x renamed `web_url`, so the SDK lookup
    # can come back empty — recover the URL from the deploy output's own banner.
    if [[ -z "$DIALOGUE_SERVICE_URL" || "$DIALOGUE_SERVICE_URL" != http* ]]; then
        DIALOGUE_SERVICE_URL="$(python3 -c "
import re, sys
text = sys.stdin.read().replace('\n', '')
cleaned = re.sub(r'[│├└─🔨\s]+', '', text)
urls = re.findall(r'https://[^\s(]+\.modal\.run', cleaned)
print(urls[0] if urls else '')
" <<< "$dialogue_deploy_output" || true)"
        if [[ -n "$DIALOGUE_SERVICE_URL" ]]; then
            echo "    (URL from deploy output — SDK lookup was unavailable)"
        fi
    fi
    if [[ -z "$DIALOGUE_SERVICE_URL" ]]; then
        echo "FAIL deploy: could not retrieve Modal dialogue service URL via SDK" >&2
        exit 1
    fi
    echo "    Dialogue URL: ${DIALOGUE_SERVICE_URL}"
    echo "PASS deploy: dialogue service deployed to Modal"

    # The text-LLM service (Qwen2.5-32B): source scoring, book association, and
    # the writing-assistant eval judge. A third Modal app in the same vision tree,
    # deployed under the same guard. Qwen is an OPEN checkpoint, so — unlike the
    # gated dialogue base model — this needs no HF token to bake. LLM_APP_NAME
    # isolates a preview's app from production's. See docs/ai-inference.md.
    echo ""
    echo "==> Deploying text-LLM service to Modal (app: ${LLM_APP})..."
    _modal_deploy_llm_once() {
        LLM_APP_NAME="${LLM_APP}" \
        HF_TOKEN="${HF_TOKEN_FOR_MODAL:-}" \
        MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
            "$MODAL_PYTHON" -m modal deploy "${REPO_ROOT}/apps/vision/app/llm/serve.py" 2>&1
    }
    if ! llm_deploy_output="$(_modal_deploy_llm_once)"; then
        echo "    retry: Modal LLM deploy failed once; retrying in 5s..."
        sleep 5
        if ! llm_deploy_output="$(_modal_deploy_llm_once)"; then
            echo "$llm_deploy_output"
            echo "FAIL deploy: Modal LLM deploy failed twice; aborting before core" >&2
            exit 1
        fi
    fi
    echo "$llm_deploy_output"

    LLM_SERVICE_URL="$(MODAL_TOKEN_ID="${MODAL_TOKEN_ID}" MODAL_TOKEN_SECRET="${MODAL_TOKEN_SECRET}" \
        "$MODAL_PYTHON" -c "
import modal
f = modal.Function.from_name('${LLM_APP}', 'llm_api')
print(f.web_url)
" 2>/dev/null || true)"

    # Same fallback as vision/dialogue: recover the URL from the deploy banner if
    # the SDK lookup comes back empty.
    if [[ -z "$LLM_SERVICE_URL" || "$LLM_SERVICE_URL" != http* ]]; then
        LLM_SERVICE_URL="$(python3 -c "
import re, sys
text = sys.stdin.read().replace('\n', '')
cleaned = re.sub(r'[│├└─🔨\s]+', '', text)
urls = re.findall(r'https://[^\s(]+\.modal\.run', cleaned)
print(urls[0] if urls else '')
" <<< "$llm_deploy_output" || true)"
        if [[ -n "$LLM_SERVICE_URL" ]]; then
            echo "    (URL from deploy output — SDK lookup was unavailable)"
        fi
    fi
    if [[ -z "$LLM_SERVICE_URL" ]]; then
        echo "FAIL deploy: could not retrieve Modal LLM service URL via SDK" >&2
        exit 1
    fi
    echo "    LLM URL: ${LLM_SERVICE_URL}"
    echo "PASS deploy: text-LLM service deployed to Modal"

    # Score the model that was just deployed, before anything else rolls forward.
    #
    # This is the only moment a vision regression can be caught cheaply: the new
    # image is live, nothing depends on it yet, and the core app has not been
    # deployed against it. `mix eval.vision` runs the labelled corpus through the
    # production seam and fails on a drop against the recorded baseline.
    #
    # EVAL_VISION_REQUIRED=1 is the point of the exercise. Without it the task
    # SKIPS when it cannot reach a service and exits 0, which is correct for a
    # local run and useless as a gate — a deploy that quietly skips its own
    # regression check is a deploy that has no regression check.
    #
    # No database is needed: the task boots the app, but Ecto retries a missing
    # repo in the background rather than failing the boot, so this runs the same
    # whether or not the deploying machine can reach Postgres.
    if [[ "${SKIP_VISION_EVAL:-0}" == "1" ]]; then
      echo ""
      echo "SKIP deploy: vision eval skipped (SKIP_VISION_EVAL=1). The vision MODEL is unchanged in this deploy and the 512MB preview + its Neon branch cannot host the eval's app+Oban+serial-scoring load without churning the connection budget. The eval stays REQUIRED (EVAL_VISION_REQUIRED=1) on prod/stack deploys, which do not set this flag."
    else
    echo ""
    echo "==> Scoring the deployed vision model against the labelled corpus..."
    # `&& || ` capture, not a bare assignment: under `set -e` a failing command
    # substitution in an assignment aborts the whole script BEFORE the verdict
    # logic below could run — the gate would die silently instead of speaking.
    EVAL_RC=0
    # ⛔ THE EVAL READS THE DATABASE, SO IT NEEDS THE PREVIEW'S DATABASE. It was
    # invoked with VISION_SERVICE_URL alone: no DATABASE_URL and no MIX_ENV, so
    # dev config sent it to the runner's own `localhost:5432`, and it failed with
    # `tcp connect (localhost:5432)` long before it could score anything. The
    # budget check behind `mix eval.vision` reads `op.ai_spend`, which lives on
    # the preview branch this deploy just migrated.
    #
    # ⚖️ The SAME array the migration uses, not a second hand-built list. Both
    # are "a mix task run against the preview branch in prod mode", and the
    # five preceding failures in this file were each one variable missing from
    # one such list. One array means the next task added here cannot be short.
    # ⚖️ Score concurrently. Serial scoring of the 122-image corpus is
    # ~24 min of the deploy job's 60-min budget — the single biggest step — and
    # the task's own docs are explicit that concurrency moves only the latency
    # columns it records, never the per-stratum accuracy the gate reads. Held
    # under the vision cls's `max_containers=10` so the batch never queues.
    EVAL_OUT="$(cd "$REPO_ROOT" && \
            env "${preview_mix_env[@]}" \
            VISION_SERVICE_URL="${VISION_SERVICE_URL}" \
            EVAL_VISION_REQUIRED=1 \
            EVAL_VISION_CONCURRENCY="${EVAL_VISION_CONCURRENCY:-6}" \
            mix eval.vision 2>&1)" || EVAL_RC=$?
    printf '%s\n' "$EVAL_OUT"
    if [[ "$EVAL_RC" -ne 0 ]]; then
        # A regression and an eval that never ran are DIFFERENT failures, and
        # naming the wrong one misdirects the responder: a compile error on the
        # runner (missing generated schemas) was once reported as "model
        # regressed", pointing the investigation at Modal when the defect was
        # the checkout. Claim regression only when the eval itself said so.
        # ⛔ A here-string, not a pipe: as `printf … | grep -q`, an early
        # "REGRESSION" in a large eval log returns 141 under `pipefail`, so a
        # real regression took the else branch and was reported as "the eval
        # COULD NOT RUN" — exactly the misattribution the comment above exists
        # to prevent, arriving by a different route.
        # ⚠️ Both spellings, because the eval's wording moved once already: the
        # per-stratum rewrite says "A STRATUM REGRESSED" where the old message
        # said "REGRESSION", and this grep lagging behind reported a real
        # scored regression as "COULD NOT RUN" (observed on the first T4+4B
        # preview deploy, 2026-11-20). Uppercase on purpose: the eval's
        # incomplete-run message says "No regression is claimed" in lowercase,
        # and matching it would re-create the misattribution the other way.
        if grep -qE "REGRESSION|REGRESSED" <<< "$EVAL_OUT"; then
            echo "FAIL deploy: vision model regressed against its recorded baseline — stopping before the core deploy" >&2
        else
            echo "FAIL deploy: the vision eval COULD NOT RUN (exit $EVAL_RC) — that is a broken gate, not a scored regression; see the output above. Stopping, because an unscored model must not roll forward under EVAL_VISION_REQUIRED." >&2
        fi
        exit 1
    fi
    echo "PASS deploy: vision model scored, no regression"
    fi

    # Score the writing assistant through the LIVE pipeline — the deployed
    # dialogue model regenerates each golden draft and the Modal judge grades the
    # answers, exactly as a reader's turn would run.
    #
    # ⚖️ ON PROD THIS IS A HARD GATE, mirroring EVAL_VISION_REQUIRED above: a
    # prod promote sets EVAL_ASSISTANT_REQUIRED=1 and the deploy STOPS if the run
    # scores below the recorded per-dimension baseline (a regression) OR cannot
    # run as a real gate (anything other than a clean live+judge run). An
    # artifact that regressed the assistant must not roll forward, the same way a
    # regressed vision model must not. On a PREVIEW this stays report-only: a
    # preview is where a candidate is MEASURED before anyone chooses to promote
    # it, and a 512MB preview's judge run is noisy enough that gating it would
    # red on cold-start variance rather than on quality.
    if [[ -n "$DIALOGUE_SERVICE_URL" && -n "$LLM_SERVICE_URL" ]]; then
        echo ""
        echo "==> Scoring the writing assistant (live dialogue + Modal judge)..."
        # "1" on prod makes the eval a hard gate; "" on a preview leaves it
        # report-only (the mix task treats anything but "1" as not-required).
        ASSISTANT_EVAL_REQUIRED=""
        [[ "$PROD_MODE" -eq 1 ]] && ASSISTANT_EVAL_REQUIRED="1"
        # ⛔ Capture the exit code, do not swallow it: under `set -e` a failing
        # command substitution in an assignment would abort before the verdict
        # logic runs, and a bare `|| true` would turn a real regression into a
        # silent pass — the two traps the vision gate's own comments record.
        ASSISTANT_RC=0
        ASSISTANT_OUT="$(cd "$REPO_ROOT" && \
                env "${preview_mix_env[@]}" \
                DIALOGUE_SERVICE_URL="${DIALOGUE_SERVICE_URL}" \
                DIALOGUE_PROVIDER="modal" \
                LLM_SERVICE_URL="${LLM_SERVICE_URL}" \
                EVAL_ASSISTANT_REQUIRED="${ASSISTANT_EVAL_REQUIRED}" \
                mix eval.assistant --live --judge 2>&1)" || ASSISTANT_RC=$?
        printf '%s\n' "$ASSISTANT_OUT"
        if [[ "$PROD_MODE" -eq 1 ]]; then
            if [[ "$ASSISTANT_RC" -ne 0 ]]; then
                # A scored regression and an eval that could not run are DIFFERENT
                # failures; naming the wrong one misdirects the responder, so the
                # message greps the output the same way the vision gate does. A
                # here-string, not a pipe, so an early match cannot return 141
                # under pipefail and be misread as "could not run".
                # ⚠️ UPPERCASE-ONLY, mirroring the vision gate (REGRESSION|REGRESSED):
                # the eval's incomplete-run message says "No regression is claimed"
                # in lowercase, and a case-insensitive match would read THAT
                # could-not-run message as a scored regression — the exact
                # misattribution the uppercase spellings prevent. The two gates
                # must stay identical so they cannot drift (this one lagged as
                # `grep -qiE "regress"`, reopening the hazard from the other side).
                if grep -qE "REGRESSION|REGRESSED" <<< "$ASSISTANT_OUT"; then
                    echo "FAIL deploy: the writing assistant regressed against its recorded per-dimension baseline — stopping before the core promote." >&2
                else
                    echo "FAIL deploy: the writing-assistant eval COULD NOT RUN as a gate (exit $ASSISTANT_RC) — that is a broken gate, not a scored regression; see the output above. Stopping, because an unscored assistant must not roll forward under EVAL_ASSISTANT_REQUIRED." >&2
                fi
                exit 1
            fi
            echo "PASS deploy: writing assistant scored, no per-dimension regression"
        else
            echo "NOTE: assistant eval is REPORT-ONLY on a preview (exit ${ASSISTANT_RC}) — it gates only on a prod promote via EVAL_ASSISTANT_REQUIRED."
        fi
    fi
elif vision_skipped; then
    echo "SKIP: SKIP_VISION set — skipping Modal vision and dialogue deploys (no Modal spend). VISION_SERVICE_URL and DIALOGUE_SERVICE_URL left empty."
else
    echo "WARN: MODAL_TOKEN_ID/MODAL_TOKEN_SECRET not set — skipping Modal vision deploy."
fi

if [[ "$PROD_MODE" -eq 1 ]]; then
    SCRAPER_APP="${SCRAPER_APP:-thestacks-scraper}"
else
    SCRAPER_APP="${PREVIEW_SCRAPER_APP}"
fi
# Flycast, not `.internal`: the scraper is a `[[services]]` app (scale-to-zero
# via fly-proxy), and a services-exposed port is connection-refused on the
# instance's 6PN address — the same trap the VM hit (see VM_HOST below).
SCRAPER_INTERNAL_URL="http://${SCRAPER_APP}.flycast:8080"

if [[ -n "${SCRAPER_HMAC_SECRET:-}" ]]; then
    echo ""
    echo "==> Deploying scraper (app: ${SCRAPER_APP})..."
    if [[ "$PROD_MODE" -eq 0 ]]; then
        fly apps destroy "${SCRAPER_APP}" --yes 2>&1 | grep -v "^Error" || true
    fi
    ensure_fly_app "${SCRAPER_APP}"

    # Private Flycast IPv6 so `<app>.flycast` resolves; idempotent. Never
    # allocate a public IP here — the scraper must stay 6PN-only.
    fly ips allocate-v6 --private --app "${SCRAPER_APP}" 2>&1 | grep -v "^Error" || true

    fly secrets set \
        SCRAPER_HMAC_SECRET="${SCRAPER_HMAC_SECRET}" \
        RUST_LOG="info" \
        --app "${SCRAPER_APP}" --stage

    _scraper_deploy_once() {
        (cd "$REPO_ROOT" && fly deploy \
            --app "${SCRAPER_APP}" \
            --config "${REPO_ROOT}/deploy/fly.scraper.toml" \
            --image-label "pr-${SANITISED}" \
            --depot=false)
    }
    if deploy_with_retry "scraper" _scraper_deploy_once; then
        echo "PASS deploy: scraper deployed at ${SCRAPER_INTERNAL_URL}"
    else
        exit 1
    fi
elif [[ -z "${SCRAPER_HMAC_SECRET:-}" ]]; then
    echo "WARN: SCRAPER_HMAC_SECRET not set — skipping scraper deploy."
    SCRAPER_INTERNAL_URL=""
fi

if [[ "$PROD_MODE" -eq 1 ]]; then
    SEARXNG_APP="${SEARXNG_APP:-thestacks-searxng}"
else
    SEARXNG_APP="${PREVIEW_SEARXNG_APP}"
fi
# Flycast for the same reason as the scraper above — and SearXNG must never
# get a public IP: an internet-reachable metasearch instance is an open proxy.
SEARXNG_INTERNAL_URL="http://${SEARXNG_APP}.flycast:8080"

if [[ -n "${SEARXNG_SECRET_KEY:-}" ]]; then
    echo ""
    echo "==> Deploying SearXNG (app: ${SEARXNG_APP})..."
    if [[ "$PROD_MODE" -eq 0 ]]; then
        fly apps destroy "${SEARXNG_APP}" --yes 2>&1 | grep -v "^Error" || true
    fi
    ensure_fly_app "${SEARXNG_APP}"

    fly ips allocate-v6 --private --app "${SEARXNG_APP}" 2>&1 | grep -v "^Error" || true

    if [[ "$PROD_MODE" -eq 1 ]]; then
        fly apps resume "${SEARXNG_APP}" 2>&1 | grep -v "^Error" || true
    fi

    fly secrets set \
        SEARXNG_SECRET_KEY="${SEARXNG_SECRET_KEY}" \
        --app "${SEARXNG_APP}" --stage

    SETTINGS_TEMPLATE="${REPO_ROOT}/deploy/searxng/settings.yml"
    SETTINGS_RENDERED="${REPO_ROOT}/deploy/searxng/settings.rendered.yml"
    sed "s|__SEARXNG_SECRET_KEY__|${SEARXNG_SECRET_KEY}|g" \
        "${SETTINGS_TEMPLATE}" > "${SETTINGS_RENDERED}"
    trap '[[ -f "${SETTINGS_RENDERED:-/dev/null}" ]] && rm -f "${SETTINGS_RENDERED}"' EXIT

    _searxng_deploy_once() {
        # --depot=false like every other service here. Without it this one call
        # falls through to Fly's depot builder while the scraper, core and the
        # rest use the remote builder — so a depot outage failed ONLY SearXNG,
        # and did it behind the message "SearXNG deployment failed... aborting
        # so the gate doesn't run on a polluted SearXNG signal", which reads as
        # a SearXNG problem rather than a build-backend one.
        (cd "$REPO_ROOT/deploy/searxng" && fly deploy \
            --app "${SEARXNG_APP}" \
            --config "${REPO_ROOT}/deploy/fly.searxng.toml" \
            --yes \
            --depot=false)
    }

    if ! deploy_with_retry "searxng" _searxng_deploy_once; then
        rm -f "${SETTINGS_RENDERED}"
        echo "FAIL deploy: SearXNG deployment failed after retry — aborting so the gate doesn't run on a polluted SearXNG signal" >&2
        exit 1
    fi

    echo "==> Verifying SearXNG health via fly status (up to 300s)..."
    if ! wait_for_fly_checks "${SEARXNG_APP}" 300; then
        rm -f "${SETTINGS_RENDERED}"
        echo "FAIL deploy: SearXNG deploy returned 0 but fly status never reported started+passing within 300s — aborting" >&2
        exit 1
    fi
    echo "PASS deploy: SearXNG healthy at ${SEARXNG_INTERNAL_URL}"

    rm -f "${SETTINGS_RENDERED}"
else
    echo "WARN: SEARXNG_SECRET_KEY not set — skipping SearXNG deploy."
    SEARXNG_INTERNAL_URL=""
fi

if [[ "$PROD_MODE" -eq 1 ]]; then
    VM_APP="${VM_APP:-thestacks-victoriametrics}"
else
    VM_APP="${PREVIEW_VM_APP}"
fi
# The VM is a 6PN-only `[[services]]` app in BOTH environments. Direct-instance
# `<app>.internal:8428` is connection-refused — the port is only exposed via
# fly-proxy, not on the instance's 6PN address — but the Flycast address routes
# through fly-proxy and works, for the core push (Finch, inet6 pool) and for
# Grafana's datasource alike. A private Flycast IP is allocated below.
#
# ⚠️ This applied to preview only until 2026-07-28, and prod used `.internal`.
# The failure was silent and actively misleading: Mint tries IPv6 first, gets
# `:econnrefused`, then falls back to IPv4 (`inet4: true` is its default), where
# the AAAA-only 6PN name yields `:nxdomain` — so the logged error named DNS while
# the real fault was connectivity. Prod had logged
# `MetricsPusher: push failed: nxdomain` every 15s since the metrics-push cutover,
# with no metrics ingested at all. Verified on the live node before the fix:
# `getent hosts` resolved, `:inet.getaddr(h, :inet6)` returned the VM's 6PN
# address, `:inet.getaddr(h, :inet)` returned nxdomain, and
# `:gen_tcp.connect(h, 8428, [:inet6])` returned `{:error, :econnrefused}`.
VM_HOST="${VM_APP}.flycast"
VM_INTERNAL_URL="http://${VM_HOST}:8428"
METRICS_PUSH_URL=""

echo ""
echo "==> Deploying metrics store (app: ${VM_APP})..."
if [[ "$PROD_MODE" -eq 0 ]]; then
    fly apps destroy "${VM_APP}" --yes 2>&1 | grep -v "^Error" || true
fi
ensure_fly_app "${VM_APP}"

# Allocate a private Flycast IPv6 so `<app>.flycast` resolves and the
# fly-proxy-routed :8428 service is reachable (VM_HOST above). Idempotent — a
# repeat allocation is a no-op.
#
# ⚠️ This was guarded to preview until 2026-07-28, on the belief that prod
# reached the VM via `.internal`. It did not: prod's VM app had NO IPs allocated
# at all, so neither address worked and the metrics push failed continuously.
# Both environments need this.
fly ips allocate-v6 --private --app "${VM_APP}" 2>&1 | grep -v "^Error" || true

# Captured first rather than piped: `fly … | grep -q` returns 141 under
# `pipefail` when grep exits before fly finishes writing, which inverts this
# test into "the volume does not exist" and re-runs the create on every deploy.
_fly_volumes="$(fly volumes list --app "${VM_APP}" --json 2>/dev/null || true)"
if ! grep -q '"name"[: ]*"vm_data"' <<< "${_fly_volumes}"; then
    fly volumes create vm_data --app "${VM_APP}" --region iad --size 1 --yes 2>&1 \
        | grep -v "^Error" || true
fi

_vm_deploy_once() {
    (cd "$REPO_ROOT" && fly deploy \
        --app "${VM_APP}" \
        --config "${REPO_ROOT}/deploy/fly.victoriametrics.toml" \
        --ha=false --depot=false)
}
if deploy_with_retry "victoriametrics" _vm_deploy_once; then
    fly machines list --app "${VM_APP}" --json 2>/dev/null \
        | python3 -c "import json,sys; [print(m['id']) for m in json.load(sys.stdin)]" 2>/dev/null \
        | while read -r mid; do
            [[ -z "$mid" ]] && continue
            fly machine start "$mid" --app "${VM_APP}" 2>/dev/null || true
        done
    METRICS_PUSH_URL="${VM_INTERNAL_URL}"
    echo "PASS deploy: metrics store at ${VM_INTERNAL_URL}"
else
    echo "WARN: VictoriaMetrics deploy failed — core runs without metrics push (non-fatal)."
fi

# ── Deploy Grafana (PROD public + PREVIEW render-check) ──────────────────────
# Human-facing dashboards. Anonymous, read-only;
# dashboards + datasource are file-provisioned (baked into deploy/grafana/Dockerfile
# from the app's dashboard JSON). The datasource URL is env-driven (STACKS_VM_URL):
#   • PROD    — always-on public dashboards at thestacks-grafana, → the prod VM.
#   • PREVIEW — ephemeral per-PR Grafana → the preview VM, so the browser
#     dashboard-render E2E (e2e/tests/dashboards.spec.ts) can load each dashboard
#     and prove it renders live data. Torn down by cleanup-preview.sh.
# Grafana reaches the 6PN VM via the same Flycast host the core push uses. The
# earlier claim that `.internal` worked here "because Grafana is Go" was wrong:
# the obstacle is that :8428 is not exposed on the instance's 6PN address at all,
# which no resolver can work around. Both clients need fly-proxy.
# Non-fatal: a Grafana hiccup must not break the core deploy. Preview only deploys
# Grafana when the VM came up (nothing to point at otherwise). The preview Grafana
# URL is deterministic (https://${PREVIEW_GRAFANA_APP}.fly.dev) — the CI browser
# render step re-derives it from the shared preview-names, so it is not exported here.
_deploy_grafana=0
if [[ "$PROD_MODE" -eq 1 ]]; then
    GRAFANA_APP="${GRAFANA_APP:-thestacks-grafana}"
    # ⚠️ Was hardcoded to `thestacks-victoriametrics.internal:8428` until
    # 2026-07-28. That address is connection-refused on the instance's 6PN
    # (see VM_HOST above), so prod dashboards had no reachable datasource —
    # the same root cause as the metrics push, and the prior comment here
    # ("Grafana is Go — its resolver handles the IPv6-only name") misread a
    # connectivity failure as a resolver one. Use the same Flycast host.
    GRAFANA_VM_URL="${VM_INTERNAL_URL}"
    _deploy_grafana=1
elif [[ -n "$METRICS_PUSH_URL" ]]; then
    GRAFANA_APP="${PREVIEW_GRAFANA_APP}"
    GRAFANA_VM_URL="${VM_INTERNAL_URL}"
    _deploy_grafana=1
fi

if [[ "$_deploy_grafana" -eq 1 ]]; then
    echo ""
    echo "==> Deploying Grafana (app: ${GRAFANA_APP})..."
    if [[ "$PROD_MODE" -eq 0 ]]; then
        fly apps destroy "${GRAFANA_APP}" --yes 2>&1 | grep -v "^Error" || true
    fi
    ensure_fly_app "${GRAFANA_APP}"
    fly ips allocate-v4 --shared --app "${GRAFANA_APP}" 2>&1 || true

    _grafana_deploy_once() {
        (cd "$REPO_ROOT" && fly deploy "$REPO_ROOT" \
            --app "${GRAFANA_APP}" \
            --config "${REPO_ROOT}/deploy/fly.grafana.toml" \
            --env "STACKS_VM_URL=${GRAFANA_VM_URL}" \
            --env "GF_SERVER_ROOT_URL=https://${GRAFANA_APP}.fly.dev" \
            --ha=false --depot=false)
    }
    if deploy_with_retry "grafana" _grafana_deploy_once; then
        echo "PASS deploy: Grafana at https://${GRAFANA_APP}.fly.dev"
    else
        echo "WARN: Grafana deploy failed — dashboards unavailable (non-fatal)."
    fi
fi

echo ""
echo "==> Creating ephemeral Fly app (if not already exists)..."
ensure_fly_app "${CORE_APP}"

fly ips allocate-v4 --shared --app "${CORE_APP}" 2>&1 || true

# ── Stage core secrets ────────────────────────────────────────────────────────
# DATABASE_URL sourcing:
#   preview: NEON_CONNECTION_URI was populated by the Neon-branch creation block above.
#   prod:    NEON_STAGING_API_KEY is cleared → no branch → caller must provide
#            DATABASE_URL directly in the environment (from a GitHub secret in CI,
#            or an operator export for local prod-mode use).
#
# EMAIL_FROM (REQUIRED for working prod email,): the transactional
# sender address. The in-code default is Resend's `onboarding@resend.dev`
# stopgap, which CANNOT deliver to real users (apps/core/config/config.exs) —
# setting EMAIL_FROM to a verified-domain address (e.g. noreply@thestacks.app)
# is the only remaining step for working prod email. Supplied by the caller's
# environment (GitHub secret in CI / operator export), staged via the
# `${EMAIL_FROM:+...}` expansion below like the other prod secrets; the value
# is never committed here. Runbook: docs/runbooks/email-delivery-failure.md.
EFFECTIVE_DATABASE_URL="${NEON_CONNECTION_URI:-${DATABASE_URL:-}}"

# ── The least-privilege runtime connection ───────────────────────────────────
#
# `config/runtime.exs` points both runtime pools at `APP_DATABASE_URL` when it is
# set, falling back to `DATABASE_URL` when it is not. The fallback is what makes
# the whole split inert until this secret exists, so setting it here is the
# operator action that turns the grants on.
#
# ⛔ DERIVED, never a literal. The host and database differ per environment — a
# preview gets its own Neon branch — so a fixed value in `.env` would point every
# preview at whichever branch it was written for, which is a worse failure than
# not setting it at all: the app would serve, against the wrong database.
#
# So it is the owner URL with the role and password substituted. Same host, same
# database, same query string (`sslmode`, channel binding and friends survive),
# different credentials.
#
# ⚠️ Gated on the password being present, because `CREATE ROLE … PASSWORD` is
# what gave `stacks_app` a password in the first place (migration
# 20261016150000 RAISES without it). No password, no role worth connecting as,
APP_DATABASE_URL_VALUE=""
if [[ -n "${STACKS_APP_DB_PASSWORD:-}" && -n "${EFFECTIVE_DATABASE_URL}" ]]; then
    APP_DATABASE_URL_VALUE="$(
        EFFECTIVE_DATABASE_URL="$EFFECTIVE_DATABASE_URL" \
        STACKS_APP_DB_PASSWORD="$STACKS_APP_DB_PASSWORD" \
        python3 "${REPO_ROOT}/scripts/lib/derive-app-database-url.py"
    )" || APP_DATABASE_URL_VALUE=""

    if [[ -n "$APP_DATABASE_URL_VALUE" ]]; then
        echo "==> APP_DATABASE_URL will be set (runtime pools connect as stacks_app)"
    else
        echo "WARN: STACKS_APP_DB_PASSWORD is set but the owner URL could not be rewritten —"
        echo "      APP_DATABASE_URL will NOT be set, so the runtime pools keep the owner role."
    fi
else
    echo "==> APP_DATABASE_URL not set — runtime pools use the owner role (the documented fallback)"
fi

# The telemetry keepalive that wakes the log shipper (prod only — previews
# don't ship logs). Set only when the shipper will actually be deployed, so
# a shipper-less stack doesn't ping a nonexistent Flycast name every 10s.
LOG_SHIPPER_KEEPALIVE_URL=""
if [[ "$PROD_MODE" -eq 1 && -n "${LOG_SHIPPER_ACCESS_TOKEN:-}" ]]; then
    LOG_SHIPPER_KEEPALIVE_URL="http://${LOG_SHIPPER_APP:-thestacks-log-shipper}.flycast:8686"
fi

if [[ "$PROD_MODE" -eq 1 && -z "${EMAIL_FROM:-}" ]]; then
    echo "WARN: EMAIL_FROM is not set — prod email keeps the onboarding@resend.dev"
    echo "      stopgap sender, which CANNOT deliver to real users. Set it via:"
    echo "      fly secrets set EMAIL_FROM=noreply@thestacks.app -a ${CORE_APP}"
    echo "      (see docs/runbooks/email-delivery-failure.md)"
fi

fly secrets set \
    SECRET_KEY_BASE="${SECRET_KEY_BASE:-}" \
    GUARDIAN_SECRET_KEY="${GUARDIAN_SECRET_KEY:-}" \
    VISION_HMAC_SECRET="${VISION_HMAC_SECRET:-}" \
    CLOAK_KEY="${CLOAK_KEY:-}" \
    VISION_SERVICE_URL="${VISION_SERVICE_URL}" \
    ${DIALOGUE_SERVICE_URL:+DIALOGUE_SERVICE_URL="${DIALOGUE_SERVICE_URL}" DIALOGUE_PROVIDER="modal"} \
    ${LLM_SERVICE_URL:+LLM_SERVICE_URL="${LLM_SERVICE_URL}"} \
    PHX_HOST="${PHX_HOST_VALUE:-${CORE_APP}.fly.dev}" \
    ${RATE_LIMIT_AUTH:+RATE_LIMIT_AUTH="${RATE_LIMIT_AUTH}"} \
    ${EFFECTIVE_DATABASE_URL:+DATABASE_URL="${EFFECTIVE_DATABASE_URL}"} \
    ${R2_ACCOUNT_ID:+R2_ACCOUNT_ID="${R2_ACCOUNT_ID}"} \
    ${R2_ACCESS_KEY_ID:+R2_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"} \
    ${R2_SECRET_ACCESS_KEY:+R2_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"} \
    ${R2_BUCKET_NAME:+R2_BUCKET_NAME="${R2_BUCKET_NAME}"} \
    ${STORAGE_BACKEND:+STORAGE_BACKEND="${STORAGE_BACKEND}"} \
    ${UPLOAD_DIR:+UPLOAD_DIR="${UPLOAD_DIR}"} \
    ${VISION_TOGETHER_API_KEY:+VISION_TOGETHER_API_KEY="${VISION_TOGETHER_API_KEY}"} \
    ${SCRAPER_HMAC_SECRET:+SCRAPER_HMAC_SECRET="${SCRAPER_HMAC_SECRET}"} \
    ${SCRAPER_INTERNAL_URL:+SCRAPER_SERVICE_URL="${SCRAPER_INTERNAL_URL}"} \
    ${SEARXNG_INTERNAL_URL:+SEARXNG_URL="${SEARXNG_INTERNAL_URL}"} \
    ${BRAVE_SEARCH_API_KEY:+BRAVE_SEARCH_API_KEY="${BRAVE_SEARCH_API_KEY}"} \
    ${GOOGLE_BOOKS_API_KEY:+GOOGLE_BOOKS_API_KEY="${GOOGLE_BOOKS_API_KEY}"} \
    ${RESEND_API_KEY:+RESEND_API_KEY="${RESEND_API_KEY}" EMAIL_PROVIDER="resend"} \
    ${APP_DATABASE_URL_VALUE:+APP_DATABASE_URL="${APP_DATABASE_URL_VALUE}"} \
    ${STACKS_APP_DB_PASSWORD:+STACKS_APP_DB_PASSWORD="${STACKS_APP_DB_PASSWORD}"} \
    ${STACKS_DBT_DB_PASSWORD:+STACKS_DBT_DB_PASSWORD="${STACKS_DBT_DB_PASSWORD}"} \
    ${METRICS_SCRAPE_TOKEN:+METRICS_SCRAPE_TOKEN="${METRICS_SCRAPE_TOKEN}"} \
    ${METRICS_PUSH_URL:+STACKS_METRICS_PUSH_URL="${METRICS_PUSH_URL}"} \
    ${LOG_SHIPPER_KEEPALIVE_URL:+LOG_SHIPPER_KEEPALIVE_URL="${LOG_SHIPPER_KEEPALIVE_URL}"} \
    ${PROD_OWNER_EMAIL:+PROD_OWNER_EMAIL="${PROD_OWNER_EMAIL}"} \
    ${PROD_OWNER_PASSWORD:+PROD_OWNER_PASSWORD="${PROD_OWNER_PASSWORD}"} \
    ${STACKS_PROBER_EMAIL:+STACKS_PROBER_EMAIL="${STACKS_PROBER_EMAIL}"} \
    ${STACKS_PROBER_PASSWORD:+STACKS_PROBER_PASSWORD="${STACKS_PROBER_PASSWORD}"} \
    ${STACKS_E2E_TEST_HELPERS:+STACKS_E2E_TEST_HELPERS="${STACKS_E2E_TEST_HELPERS}"} \
    ${AGE_GATING_ENABLED:+AGE_GATING_ENABLED="${AGE_GATING_ENABLED}"} \
    ${INVITE_ONLY_REGISTRATION:+INVITE_ONLY_REGISTRATION="${INVITE_ONLY_REGISTRATION}"} \
    ${RATE_LIMIT_PUBLIC:+RATE_LIMIT_PUBLIC="${RATE_LIMIT_PUBLIC}"} \
    ${RATE_LIMIT_E2E_HELPER:+RATE_LIMIT_E2E_HELPER="${RATE_LIMIT_E2E_HELPER}"} \
    ${SMOKE_TESTS_ENABLED:+SMOKE_TESTS_ENABLED="${SMOKE_TESTS_ENABLED}"} \
    ${EMAIL_FROM:+EMAIL_FROM="${EMAIL_FROM}"} \
    --app "${CORE_APP}" --stage

if [[ "$PROD_MODE" -eq 1 ]]; then
    echo ""
    echo "==> Ensuring test-helper flag is unset on ${CORE_APP} (prod safety)..."
    fly secrets unset STACKS_E2E_TEST_HELPERS --app "${CORE_APP}" --stage 2>/dev/null \
        || echo "    (STACKS_E2E_TEST_HELPERS not present — nothing to unset)"
    echo "==> Ensuring smoke-test flag is unset on ${CORE_APP} (prod safety)..."
    fly secrets unset SMOKE_TESTS_ENABLED --app "${CORE_APP}" --stage 2>/dev/null \
        || echo "    (SMOKE_TESTS_ENABLED not present — nothing to unset)"
fi

if [[ "$PROD_MODE" -eq 0 && -z "${RESEND_API_KEY:-}" ]]; then
    echo ""
    echo "==> Ensuring Resend is unset on ${CORE_APP} (preview uses Swoosh Local mailbox for E2E)..."
    fly secrets unset RESEND_API_KEY EMAIL_PROVIDER --app "${CORE_APP}" --stage 2>/dev/null \
        || echo "    (RESEND_API_KEY/EMAIL_PROVIDER not present — nothing to unset)"
fi

if [[ "$PROD_MODE" -eq 1 ]]; then
    echo ""
    echo "==> Verifying DATABASE_URL was composed for ${CORE_APP}..."
    if [[ -z "${EFFECTIVE_DATABASE_URL:-}" ]]; then
        echo "FAIL deploy: DATABASE_URL is empty." >&2
        echo "  Prod mode requires DATABASE_URL from the calling environment." >&2
        echo "  In CI, verify the 'Compose DATABASE_URL' step in" >&2
        echo "  .github/workflows/deploy-production.yml ran and produced a" >&2
        echo "  non-empty value from the STACKS_PROD_DB_* component secrets." >&2
        exit 1
    fi
    echo "PASS deploy: DATABASE_URL composed (length: ${#EFFECTIVE_DATABASE_URL})"
fi

echo ""
echo "==> Generating Elm proto decoders..."
if [[ -f "$REPO_ROOT/scripts/gen-elm-proto.sh" ]]; then
    bash "$REPO_ROOT/scripts/gen-elm-proto.sh" \
        || { echo "FAIL deploy: proto Elm generation failed"; exit 1; }
    if [[ ! -d "$REPO_ROOT/proto/gen/elm" ]] || [[ -z "$(ls -A "$REPO_ROOT/proto/gen/elm" 2>/dev/null)" ]]; then
        echo "FAIL deploy: proto/gen/elm/ is empty after generation"; exit 1
    fi
    echo "    proto/gen/elm/ generated"
else
    echo "FAIL deploy: scripts/gen-elm-proto.sh not found"
    exit 1
fi

echo ""
echo "==> Rebuilding frontend assets via esbuild..."
if command -v node &>/dev/null && [[ -f "$REPO_ROOT/apps/core/assets/build.js" ]]; then
    echo "    Clearing Elm incremental build cache (elm-stuff/)..."
    rm -rf "$REPO_ROOT/apps/core/assets/elm/elm-stuff"
    (cd "$REPO_ROOT/apps/core/assets" && node build.js --production) \
        || { echo "FAIL deploy: frontend build failed"; exit 1; }
    echo "    app.js rebuilt"
    if [[ -d "$REPO_ROOT/apps/core/priv/static/textures" ]]; then
        echo "    textures: $(ls "$REPO_ROOT/apps/core/priv/static/textures/" | wc -l | tr -d ' ') files in priv/static/textures/"
    else
        echo "    WARN: priv/static/textures/ not found after build — mix phx.digest will fail"
    fi
else
    echo "    SKIP: node or build.js not found — Docker build will handle it"
fi

CORE_URL="https://${CORE_APP}.fly.dev"

echo ""
echo "==> Deploying ${CORE_APP}..."
ASSET_HASH="$(date +%s)-$(git rev-parse --short HEAD)"

CORE_HA_FLAG=()
if [[ "$PROD_MODE" -eq 0 ]]; then
    CORE_HA_FLAG=(--ha=false --vm-memory 1024)
fi
_core_deploy_once() {
    (cd "$REPO_ROOT" && fly deploy \
        --app "${CORE_APP}" \
        --config "${REPO_ROOT}/deploy/fly.core.toml" \
        --image-label "pr-${SANITISED}" \
        --depot=false \
        ${CORE_HA_FLAG[@]+"${CORE_HA_FLAG[@]}"} \
        --build-arg "ASSET_HASH=${ASSET_HASH}")
}
if ! deploy_with_retry "core" _core_deploy_once; then
    echo "FAIL deploy: core app deployment failed"
    exit 1
fi
echo "PASS deploy: core app deployed"

echo ""
echo "==> Signaling Fly proxy to route traffic..."
fly_machine_ids "${CORE_APP}" | while read -r mid; do
    [[ -z "$mid" ]] && continue
    fly machines start "$mid" --app "${CORE_APP}" 2>/dev/null && \
        echo "    Signaled machine ${mid}" || true
done
sleep 5

echo "==> Waiting for ${CORE_URL}/api/health..."
_PROXY_PORT=14987
fly proxy "${_PROXY_PORT}:4000" --app "${CORE_APP}" >/dev/null 2>&1 &
_PROXY_PID=$!

RETRIES=60
until curl -sf --max-time 10 "http://localhost:${_PROXY_PORT}/api/health" >/dev/null 2>&1 \
   || curl -sf --max-time 10 "${CORE_URL}/api/health" >/dev/null 2>&1; do
    if [[ $RETRIES -le 0 ]]; then
        kill "${_PROXY_PID}" 2>/dev/null || true
        echo "--- Fly app logs (last 30 lines) ---"
        (fly logs --app "${CORE_APP}" 2>&1 & sleep 8; kill %1 2>/dev/null) | tail -30 || true
        echo "--- End logs ---"
        echo "FAIL deploy: health check timed out for ${CORE_URL}"
        exit 1
    fi
    echo "    Not ready — retrying in 5s ($RETRIES attempts left)..."
    sleep 5
    ((RETRIES--))
done
kill "${_PROXY_PID}" 2>/dev/null || true
wait "${_PROXY_PID}" 2>/dev/null || true
echo "PASS deploy: health check passed"

echo ""
echo "==> Running migrations on ${CORE_APP}..."
machine_id="$(fly_machine_started_id "${CORE_APP}")"

if [[ -n "${machine_id}" ]]; then
    deploy_with_retry "in-container data corrections" \
        fly machine exec "${machine_id}" \
        "/bin/sh -c \"/app/bin/core eval 'Stacks.Release.correct_data(apply: true)'\"" \
        --app "${CORE_APP}" --timeout 60 \
        || { echo "FAIL deploy: data corrections failed"; exit 1; }
    echo "PASS deploy: data corrections applied"

    deploy_with_retry "in-container migrate" \
        fly machine exec "${machine_id}" \
        "/bin/sh -c \"/app/bin/core eval 'Stacks.Release.migrate()'\"" \
        --app "${CORE_APP}" --timeout 60 \
        || { echo "FAIL deploy: migrations failed"; exit 1; }
    echo "PASS deploy: migrations applied"

    echo "==> Verifying migration integrity (repo migrations vs applied)..."
    applied_versions="$(fly machine exec "${machine_id}" \
        "/bin/sh -c \"/app/bin/core eval 'Stacks.Release.print_applied_versions()'\"" \
        --app "${CORE_APP}" --timeout 60 2>/dev/null \
        | grep -oE 'APPLIED_VERSION [0-9]+' | awk '{print $2}' | sort -u)"
    repo_versions="$(find "${REPO_ROOT}/apps/core/priv/repo/migrations" -name '*.exs' -type f 2>/dev/null \
        | xargs -n1 basename 2>/dev/null | grep -oE '^[0-9]+' | sort -u)"
    if [[ -z "${applied_versions//[[:space:]]/}" ]]; then
        echo "FAIL deploy: could not read applied migration versions from ${CORE_APP} — cannot verify integrity" >&2
        exit 1
    fi
    unapplied="$(comm -23 <(echo "${repo_versions}") <(echo "${applied_versions}") | grep -E '^[0-9]+' || true)"
    if [[ -n "${unapplied//[[:space:]]/}" ]]; then
        echo "FAIL deploy: migrations present in the repo are NOT applied on ${CORE_APP}'s DB:" >&2
        echo "${unapplied}" | sed 's/^/  - /' >&2
        echo "  The deployed image is missing a migration — most often an uncommitted or" >&2
        echo "  untracked migration file that was absent at image-build time. Commit the" >&2
        echo "  migration (so it is embedded in the image) and redeploy. Deploying with a" >&2
        echo "  schema behind the code causes fail-closed outages." >&2
        exit 1
    fi
    echo "PASS deploy: migration integrity verified ($(echo "${repo_versions}" | grep -cE '^[0-9]+') repo migrations all applied)"

    if [[ "$PROD_MODE" -eq 1 ]]; then
        echo ""
        echo "==> Seeding ${CORE_APP} (prod owner + prober)..."
        deploy_with_retry "prod owner seed" \
            fly machine exec "${machine_id}" \
            "/bin/sh -c \"/app/bin/core eval 'Stacks.Release.seed_prod()'\"" \
            --app "${CORE_APP}" --timeout 60 \
            || { echo "FAIL deploy: prod seed failed"; exit 1; }
        echo "PASS deploy: prod owner seed applied"

        if [[ -n "${STACKS_PROBER_EMAIL:-}" && -n "${STACKS_PROBER_PASSWORD:-}" ]]; then
            deploy_with_retry "prober seed" \
                fly machine exec "${machine_id}" \
                "/bin/sh -c \"/app/bin/core eval 'Stacks.Release.seed_prober()'\"" \
                --app "${CORE_APP}" --timeout 60 \
                || { echo "FAIL deploy: prober seed failed"; exit 1; }
            echo "PASS deploy: prober seed applied"
        fi
    else
        SEEDS_FILE="apps/core/priv/repo/seeds.exs"
        seeds_changed=1  # default-on; flipped to 0 only when we confirm no diff
        if (cd "$REPO_ROOT" && git rev-parse --verify origin/main >/dev/null 2>&1); then
            if (cd "$REPO_ROOT" && git diff --quiet origin/main HEAD -- "$SEEDS_FILE" 2>/dev/null); then
                seeds_changed=0
            fi
        else
            echo "    (origin/main not fetched — will run preview seed unconditionally)"
        fi

        if [[ $seeds_changed -eq 0 ]]; then
            echo ""
            echo "==> Skipping preview seed: ${SEEDS_FILE} matches origin/main"
            echo "    Preview branch inherited fixtures from staging via Neon CoW."
            echo "    (staging is kept fresh by reseed-staging.yml on every push to main)"
        else
            echo ""
            echo "==> Seeding ${CORE_APP} (preview dev fixtures — seeds.exs differs from main)..."
            deploy_with_retry "preview seed" \
                fly machine exec "${machine_id}" \
                "/bin/sh -c \"/app/bin/core rpc 'Stacks.Release.seed_live()'\"" \
                --app "${CORE_APP}" --timeout 180 \
                || { echo "FAIL deploy: preview seed failed"; exit 1; }
            echo "PASS deploy: preview dev fixtures seeded"
        fi

        # ⚖️ OPTIONAL BY THE SAME GUARD PROD USES. With both prober variables
        # set, the preview gets the account the SLO prober authenticates as,
        # so the gate's availability probes measure the stack instead of
        # 4xx-ing on a missing fixture — which once turned an untestable third
        # of the gate into a formal availability breach (0.7143 with zero 5xx
        # and zero timeouts). Unset, this block is a no-op and previews behave
        # exactly as before.
        #
        # ⛔ `rpc`, never `eval`: a second BEAM OOMs the 512MB preview VM.
        # Runs after BOTH seed paths above, because a CoW-inherited branch
        # lacks the account just as a freshly-seeded one does; `seed_prober/0`
        # is idempotent and the account's role is plain "user", so re-running
        # on every preview deploy is safe by design.
        if [[ -n "${STACKS_PROBER_EMAIL:-}" && -n "${STACKS_PROBER_PASSWORD:-}" ]]; then
            deploy_with_retry "preview prober seed" \
                fly machine exec "${machine_id}" \
                "/bin/sh -c \"/app/bin/core rpc 'Stacks.Release.seed_prober()'\"" \
                --app "${CORE_APP}" --timeout 60 \
                || { echo "FAIL deploy: preview prober seed failed"; exit 1; }
            echo "PASS deploy: preview prober account seeded"
        fi
    fi
else
    echo "FAIL deploy: no running machine — migrations and seeds did NOT run." >&2
    echo "       The stack is PARTIAL: on a preview it may still serve 200s, because the Neon branch" >&2
    echo "       inherits staging's schema and data. Do not use it. Tear down and redeploy" >&2
    echo "       (scripts/deploy-preview.sh tears down by default)." >&2
    exit 1
fi

# ── Deploy log shipper (prod only) ────────────────────────────────────────────
# One shipper per Fly org, not per preview. Fly's NATS log broadcast is
# org-scoped (`logs.>` emits every app's stdout/stderr), so a single
# subscriber captures core + vision + scraper + SearXNG + every preview
# app — we'd waste money + burn Axiom quota running one per PR. The
# preview branch of this script therefore skips the shipper entirely;
# preview logs still reach Axiom via the single prod shipper.
#
# Graceful-on-failure: the shipper going down doesn't block a release.
# Logs simply stop flowing to Axiom until the next successful deploy.
# Monitor via Axiom-side "no ingest for N min" alerts (future work).
#
# First-deploy bootstrap: if `thestacks-log-shipper` doesn't exist yet,
# `fly apps create` makes it, secrets stage, `fly deploy` builds the
# image from deploy/log-shipper/Dockerfile. No manual operator step.
if [[ "$PROD_MODE" -eq 1 ]]; then
    if [[ -z "${LOG_SHIPPER_ACCESS_TOKEN:-}" ]]; then
        echo "WARN: LOG_SHIPPER_ACCESS_TOKEN not set — skipping log shipper deploy (logs will not persist beyond Fly's short retention)."
    else
        LOG_SHIPPER_APP="${LOG_SHIPPER_APP:-thestacks-log-shipper}"
        echo ""
        echo "==> Deploying log shipper (app: ${LOG_SHIPPER_APP})..."

        ensure_fly_app "${LOG_SHIPPER_APP}"

        # Private Flycast IPv6 so the core keepalive can reach (and wake) the
        # proxied vector health port. Never a public IP — 6PN-only.
        fly ips allocate-v6 --private --app "${LOG_SHIPPER_APP}" 2>&1 | grep -v "^Error" || true

        fly secrets set \
            LOG_SHIPPER_ACCESS_TOKEN="${LOG_SHIPPER_ACCESS_TOKEN}" \
            AXIOM_TOKEN="${AXIOM_TOKEN:-}" \
            AXIOM_DATASET="${AXIOM_DATASET:-}" \
            --app "${LOG_SHIPPER_APP}" --stage

        _log_shipper_deploy_once() {
            # --depot=false for the same reason as every other service: without
            # it this falls through to the depot builder alone. Here the cost is
            # quieter than elsewhere — this deploy is graceful-on-failure, so a
            # depot outage would simply stop logs reaching Axiom rather than
            # failing the release.
            (cd "$REPO_ROOT/deploy/log-shipper" && fly deploy \
                --app "${LOG_SHIPPER_APP}" \
                --config "${REPO_ROOT}/deploy/fly.log-shipper.toml" \
                --yes \
                --depot=false)
        }

        if deploy_with_retry "log-shipper" _log_shipper_deploy_once; then
            echo "==> Verifying log shipper health via fly status (up to 300s)..."
            if wait_for_fly_checks "${LOG_SHIPPER_APP}" 300; then
                echo "PASS deploy: log shipper deployed"
            else
                echo "WARN deploy: log shipper deploy returned 0 but fly status never reported passing checks within 300s — logs may not ship until next deploy, core unaffected"
            fi
        else
            echo "WARN deploy: log shipper deployment failed — logs will not ship this cycle, core unaffected"
        fi
    fi
fi

if vision_skipped; then
    echo "SKIP warmup: SKIP_VISION set — vision not deployed, skipping warmup"
else

WARMUP_EMAIL="${PROBE_SEED_EMAIL:-owner@thestacks.app}"
WARMUP_PASSWORD="${PROBE_SEED_PASSWORD:-dev-password-123}"

warmup_canaries=(
    "${REPO_ROOT}/images/barcode_isbn_clean.jpg"
    "${REPO_ROOT}/images/not_a_book.jpg"
    "${REPO_ROOT}/images/screenshot_image_reversed.jpg"
    "${REPO_ROOT}/images/screenshot_image_reversed_and_cut_off.jpg"
    "${REPO_ROOT}/images/screenshot_mildly_obscured.jpg"
    "${REPO_ROOT}/images/screenshot_mixed_text.jpg"
)

echo ""
echo "==> Vision pipeline warmup against ${CORE_URL}/api/upload..."

echo "    Waiting for external edge routing (${CORE_URL}/api/health)..."
edge_ready=0
for _ in $(seq 1 24); do
    edge_code="$(curl -4 -s -o /dev/null -w "%{http_code}" \
        --max-time 5 "${CORE_URL}/api/health" || true)"
    if [[ "${edge_code}" == "200" ]]; then
        edge_ready=1
        echo "    Edge routing ready (HTTP 200)."
        break
    fi
    sleep 5
done
if [[ $edge_ready -ne 1 ]]; then
    echo "WARN warmup: external edge never returned HTTP 200 (last: ${edge_code}) — skipping vision warmup"
    echo ""
    echo "PASS deploy: stack is live at ${CORE_URL}"
    echo "    Core app:    ${CORE_APP}"
    echo "    Modal app:   ${MODAL_APP}"
    echo "    Neon branch: ${NEON_BRANCH_NAME}"
    exit 0
fi

# ⛔ THE PROOF A BROWSER WOULD HAVE. State-changing API requests are refused
# without a double-submit proof: the readable `stacks_csrf` cookie echoed in an
# `X-CSRF-Token` header. This script is not a browser, so it has to do by hand
# what a browser does for free — fetch a page to be issued the cookie, then send
# the matching header on every write below.
#
# ⚠️ Login is deliberately NOT exempt from that check. Login CSRF is a real
# attack (an attacker forcing a victim's browser to sign in as the attacker, so
# subsequent activity lands in an account they control), so the route that
# starts a session is exactly the wrong one to carve out.
WARMUP_JAR="$(mktemp)"
curl -4 -s -o /dev/null --cookie-jar "${WARMUP_JAR}" --max-time 15 "${CORE_URL}/" || true
WARMUP_PROOF="$(awk '$6 == "stacks_csrf" { print $7 }' "${WARMUP_JAR}" | tail -1)"
# The jar holds a live session proof, so it does not outlive the script.
trap 'rm -f "${WARMUP_JAR}"' EXIT
if [[ -z "${WARMUP_PROOF}" ]]; then
    echo "FAIL warmup: the page response issued no stacks_csrf cookie, so every write below"
    echo "     would be refused with 403 csrf_check_failed and read as a credentials problem."
    echo "     Check that StacksWeb.Plugs.CsrfCookie is on the :spa pipeline."
    rm -f "${WARMUP_JAR}"
    exit 1
fi

login_body_file="$(mktemp)"
login_payload_file="$(mktemp)"
python3 -c "import json,sys; json.dump({'email':sys.argv[1],'password':sys.argv[2]}, sys.stdout)" \
    "${WARMUP_EMAIL}" "${WARMUP_PASSWORD}" > "${login_payload_file}"
smoke_login_code="$(curl -4 -s -o "${login_body_file}" -w "%{http_code}" \
    --max-time 30 \
    "${CORE_URL}/api/auth/login" \
    -b "${WARMUP_JAR}" \
    -H "X-CSRF-Token: ${WARMUP_PROOF}" \
    -H "Content-Type: application/json" \
    --data-binary @"${login_payload_file}" \
    || true)"
rm -f "${login_payload_file}"
smoke_login="$(cat "${login_body_file}" 2>/dev/null || true)"
rm -f "${login_body_file}"
smoke_token="$(echo "${smoke_login}" | python3 -c \
    "import json,sys; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || true)"

if [[ -z "${smoke_token}" ]]; then
    echo "FAIL warmup: could not authenticate as warmup user (HTTP ${smoke_login_code})"
    if [[ "${smoke_login_code}" == "403" ]]; then
        echo "    A 403 here is the CSRF check, NOT the credentials: the body names the reason"
        echo "    (absent_header / absent_cookie / mismatched). Response: ${smoke_login}"
    else
        echo "    Check PROBE_SEED_EMAIL / PROBE_SEED_PASSWORD."
    fi
    exit 1
fi

echo "    Uploading ${#warmup_canaries[@]} canaries in parallel (init → PUT → commit)..."
warmup_dir="$(mktemp -d)"
upload_pids=()
for img in "${warmup_canaries[@]}"; do
    (
        img_name="$(basename "$img")"

        init_body="${warmup_dir}/init_${img_name}"
        init_code="$(curl -4 -s -o "${init_body}" -w "%{http_code}" \
            --max-time 15 \
            -X POST "${CORE_URL}/api/upload/init" \
            -b "${WARMUP_JAR}" -H "X-CSRF-Token: ${WARMUP_PROOF}" \
            -H "Authorization: Bearer ${smoke_token}" \
            -H "Content-Type: application/json" \
            -d '{"content_type":"image/jpeg"}' 2>/dev/null || true)"

        if [[ "${init_code}" != "201" ]]; then
            echo "    ${img_name}: init returned ${init_code} — skipping"
            exit 0
        fi

        img_id="$(python3 -c \
            "import json,sys; print(json.load(open('${init_body}')).get('image_id',''))" \
            2>/dev/null || true)"
        upload_url="$(python3 -c \
            "import json,sys; print(json.load(open('${init_body}')).get('upload_url',''))" \
            2>/dev/null || true)"

        if [[ -z "${img_id}" || -z "${upload_url}" ]]; then
            echo "    ${img_name}: init response missing image_id or upload_url — skipping"
            exit 0
        fi

        # ⛔ `upload_url` MAY BE OUR OWN API, and whether it is cannot be known
        # until runtime. `/api/upload/init` returns a RELATIVE url on this stack
        # — measured: `upload_url` starts with `/` — which resolves to
        # `${CORE_URL}` below and is therefore a state-changing request to us,
        # needing the proof like any other. Against a real object store the same
        # field is an absolute presigned URL, where the proof must NOT be sent:
        # it would be an unsigned header on a signed request (breaking the
        # signature) and would hand our CSRF token to a third party.
        #
        # ⚠️ So the branch is the point, not the duplication. A single call that
        # always sent the proof would break real presigned uploads; one that
        # never did fails here with 403 — which is what happened, reported as
        # "PUT to upload_url returned 403" and read as a broken object store.
        upload_is_ours=0
        if [[ "${upload_url}" == /* ]]; then
            upload_url="${CORE_URL}${upload_url}"
            upload_is_ours=1
        elif [[ "${upload_url}" == "${CORE_URL}"* ]]; then
            upload_is_ours=1
        fi

        if [[ ${upload_is_ours} -eq 1 ]]; then
            put_code="$(curl -4 -s -o /dev/null -w "%{http_code}" \
                --max-time 30 \
                -X PUT "${upload_url}" \
                -b "${WARMUP_JAR}" \
                -H "X-CSRF-Token: ${WARMUP_PROOF}" \
                -H "Authorization: Bearer ${smoke_token}" \
                -H "Content-Type: image/jpeg" \
                --data-binary "@${img}" 2>/dev/null || true)"
        else
            put_code="$(curl -4 -s -o /dev/null -w "%{http_code}" \
                --max-time 30 \
                -X PUT "${upload_url}" \
                -H "Content-Type: image/jpeg" \
                --data-binary "@${img}" 2>/dev/null || true)"
        fi

        if [[ "${put_code}" != "200" ]]; then
            echo "    ${img_name}: PUT to upload_url returned ${put_code} — skipping"
            exit 0
        fi

        commit_body="${warmup_dir}/commit_${img_name}"
        commit_code="$(curl -4 -s -o "${commit_body}" -w "%{http_code}" \
            --max-time 15 \
            -X POST "${CORE_URL}/api/upload/${img_id}/commit" \
            -b "${WARMUP_JAR}" -H "X-CSRF-Token: ${WARMUP_PROOF}" \
            -H "Authorization: Bearer ${smoke_token}" 2>/dev/null || true)"

        if [[ "${commit_code}" == "202" ]]; then
            echo "${img_id}" > "${warmup_dir}/id_${img_name}"
        else
            echo "    ${img_name}: commit returned ${commit_code} — skipping"
        fi
    ) &
    upload_pids+=("$!")
done
for pid in "${upload_pids[@]}"; do wait "$pid" 2>/dev/null || true; done

warmup_ids=()
for img in "${warmup_canaries[@]}"; do
    img_name="$(basename "$img")"
    id_file="${warmup_dir}/id_${img_name}"
    if [[ -f "$id_file" ]] && img_id="$(cat "$id_file")" && [[ -n "$img_id" ]]; then
        warmup_ids+=("$img_id")
        echo "    ${img_name}: accepted (image_id=${img_id})"
    else
        echo "    ${img_name}: upload did not return 202 — skipping"
    fi
done

rm -rf "${warmup_dir}"

if [[ ${#warmup_ids[@]} -eq 0 ]]; then
    echo "WARN warmup: all uploads failed — app may be broken, but the deploy step already passed health checks"
elif [[ ${#warmup_ids[@]} -lt ${#warmup_canaries[@]} ]]; then
    echo "WARN warmup: only ${#warmup_ids[@]}/${#warmup_canaries[@]} canaries accepted — partial queue"
else
    echo "PASS warmup: ${#warmup_ids[@]} canaries queued — Oban vision jobs will scale Modal in parallel with the gate"
fi
fi

if vision_skipped; then
    echo "SKIP probe: SKIP_VISION set — skipping vision completion probe"
elif [[ ${#warmup_ids[@]} -gt 0 ]]; then
    probe_id="${warmup_ids[0]}"
    echo ""
    echo "==> Vision pipeline completion probe (image_id=${probe_id})..."
    echo "    Waiting up to 180s for terminal status (resolved|rejected)..."

    probe_log="$(mktemp)"
    # The stream is on the standard `:authenticated` pipeline — the bespoke
    # `?token=` SSE auth was removed, and the SPA's EventSource authenticates
    # with the same-origin session cookie. curl can send the header EventSource
    # cannot, so the probe authenticates with the smoke login's Bearer (the same
    # token init/commit above used); a `?token=` query param is ignored now.
    (curl -4 -sN --max-time 180 \
        -H "Accept: text/event-stream" \
        -H "Authorization: Bearer ${smoke_token}" \
        "${CORE_URL}/api/upload/${probe_id}/stream" 2>/dev/null \
        > "${probe_log}") &
    probe_pid=$!

    probe_terminal=""
    probe_started=$(date +%s)
    while [[ -z "${probe_terminal}" ]]; do
        if [[ -f "${probe_log}" ]]; then
            if grep -q '"status":"resolved"' "${probe_log}" 2>/dev/null; then
                probe_terminal="resolved"
                break
            fi
            if grep -q '"status":"rejected"' "${probe_log}" 2>/dev/null; then
                probe_terminal="rejected"
                break
            fi
        fi
        if (( $(date +%s) - probe_started >= 180 )); then
            break
        fi
        if ! kill -0 "${probe_pid}" 2>/dev/null; then
            break
        fi
        sleep 2
    done

    kill "${probe_pid}" 2>/dev/null || true
    wait "${probe_pid}" 2>/dev/null || true

    if [[ "${probe_terminal}" == "resolved" ]]; then
        echo "PASS probe: vision pipeline reached 'resolved' for ${probe_id}"
    elif [[ "${probe_terminal}" == "rejected" ]]; then
        echo "PASS probe: vision pipeline reached 'rejected' for ${probe_id} (pipeline functional)"
    else
        echo "FAIL probe: vision pipeline did NOT reach a terminal status within 180s" >&2
        echo "  Last 20 lines of SSE stream from ${CORE_URL}/api/upload/${probe_id}/stream:" >&2
        tail -20 "${probe_log}" >&2 || true
        echo "" >&2
        echo "  Investigate: Modal logs for ${MODAL_APP} (modal app logs --app ${MODAL_APP})," >&2
        echo "  HMAC secret alignment between core (VISION_HMAC_SECRET) and Modal," >&2
        echo "  and recent commits to apps/vision/." >&2
        rm -f "${probe_log}"
        exit 1
    fi
    rm -f "${probe_log}"
fi

sleep 15

echo ""
echo "PASS deploy: stack is live at ${CORE_URL}"
echo "    Core app:    ${CORE_APP}"
echo "    Modal app:   ${MODAL_APP}"
echo "    Neon branch: ${NEON_BRANCH_NAME}"
