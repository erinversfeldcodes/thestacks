#!/usr/bin/env bash
# test/platform/promote_assistant_isolation_test.sh
#
# scripts/promote-assistant-artifacts.sh --check-isolation holds ONE safety
# invariant: a PROD promote resolves only prod-scoped artifacts, so prod can
# never read a preview-built adapter or a preview Neon branch. This suite pins
# that invariant by running the REAL gate under controlled environments — the
# --check-isolation path is pure shell and exits before any stack call, so it
# needs no network and no sandbox, and it writes nothing.
#
# ⛔ GREEN MEANS NOTHING WITHOUT THE RED. The hostile-env cases below MUST see the
# gate REFUSE (exit 1): delete the NEON_CONNECTION_URI guard or the staging
# DATABASE_URL guard and those cases go red here — that is the point. The
# clean-prod and preview cases are the other half: a gate that refuses an honest
# env is as broken as one that never refuses, and the preview case proves the
# refusal is PROD-scoped, not a blanket "NEON_CONNECTION_URI present" check.
#
# Each case runs with env -i so NOTHING from the runner's environment (a sourced
# .env, an exported staging URL) leaks into it: only PATH/HOME and CI=1 (which
# stops the gate sourcing .env) plus the case's own variables are present.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=lib/assert.sh
source "$HERE/lib/assert.sh"

GATE="$REPO_ROOT/scripts/promote-assistant-artifacts.sh"
assert_path_exists "$GATE" "the promote gate script exists"

# Run the gate in a pristine environment. $1 is non-empty for a PROD promote,
# empty for a PREVIEW one; the remaining args are VAR=value assignments the case
# wants present (e.g. a hostile NEON_CONNECTION_URI).
run_gate() {
    local prod="$1"
    shift
    OUT="$(cd "$REPO_ROOT" && env -i PATH="$PATH" HOME="${HOME:-/tmp}" CI=1 "$@" \
        bash scripts/promote-assistant-artifacts.sh ${prod:+--production} --check-isolation 2>&1)"
    RC=$?
}

# ── clean PROD env passes ─────────────────────────────────────────────────────

test_case "clean_prod_env_passes" \
    "a prod promote with no preview connection resolves only prod-scoped artifacts"
run_gate 1
assert_exit_zero "$RC" "a clean prod env is accepted"
assert_contains "$OUT" "a PROD promote resolves only prod-scoped artifacts" \
    "the gate confirms the prod resolution"
assert_contains "$OUT" "env-isolation assertions only" \
    "and reports it checked isolation and promoted nothing"
assert_not_contains "$OUT" "REFUSE" "a clean prod env is not refused"

# ── hostile: a preview Neon-branch connection under --production REFUSES ───────

test_case "prod_with_preview_neon_connection_refuses" \
    "NEON_CONNECTION_URI (a preview-branch connection) set under --production is refused"
run_gate 1 NEON_CONNECTION_URI='postgres://preview-branch.example/db'
assert_exit_nonzero "$RC" "the prod promote refuses a preview Neon-branch connection"
assert_contains "$OUT" "a preview Neon-branch connection (NEON_CONNECTION_URI) is set" \
    "the refusal names the hostile variable"
assert_not_contains "$OUT" "env-isolation assertions only" \
    "it refused BEFORE the pass line — prod never reads a preview branch"

# ── hostile: DATABASE_URL on the staging/preview Neon project REFUSES ──────────

test_case "prod_with_staging_database_url_refuses" \
    "a DATABASE_URL pointing at the staging/preview Neon project is refused under --production"
run_gate 1 NEON_STAGING_PROJECT_ID='staging-proj-xyz' \
    DATABASE_URL='postgres://u@h/staging-proj-xyz-db'
assert_exit_nonzero "$RC" "the prod promote refuses a staging-project DATABASE_URL"
assert_contains "$OUT" "references the staging/preview Neon project" \
    "the refusal names the staging project it matched"
assert_not_contains "$OUT" "env-isolation assertions only" \
    "it refused before the pass line"

# ── clean PREVIEW env passes ──────────────────────────────────────────────────

test_case "clean_preview_env_passes" \
    "a preview promote with no prod context resolves only preview-scoped artifacts"
run_gate ""
assert_exit_zero "$RC" "a clean preview env is accepted"
assert_contains "$OUT" "a PREVIEW promote resolves only preview-scoped artifacts" \
    "the gate confirms the preview resolution"

# ── the invariant is PROD-scoped: a preview promote with NEON_CONNECTION_URI set
#    is NOT refused (that connection is exactly how a preview runs) ─────────────

test_case "preview_with_neon_connection_is_not_refused" \
    "NEON_CONNECTION_URI set under a PREVIEW promote is allowed — the guard is prod-only"
run_gate "" NEON_CONNECTION_URI='postgres://preview-branch.example/db'
assert_exit_zero "$RC" "a preview promote with a preview connection passes"
assert_not_contains "$OUT" "REFUSE" \
    "the refusal is scoped to prod — a preview reading a preview branch is correct"

summarise
