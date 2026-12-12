#!/usr/bin/env bash
# test/platform/check_assistant_promoted_test.sh
#
# scripts/check-assistant-promoted.sh is the promotion / merge gate for the
# writing-assistant eval baseline. Besides refusing the dummy placeholder, it
# carries an ANTI-VACUITY FLOOR: a baseline that exists but records no scored
# dimension (empty, truncated, or placeholder:false-but-empty) must FAIL rather
# than fall through to "OK" having proven nothing — the same
# empty-population-reads-as-a-pass shape the sibling gates refuse. This suite
# pins the floor against a SANDBOX corpus, so the cases stay asserted as the real
# baseline comes and goes.
#
# ⛔ THE DISCRIMINATOR IS THE placeholder:false-BUT-EMPTY CASE. A plain empty file
# could be caught by several things; a baseline that CLEARS the placeholder check
# yet scores nothing is exactly what the floor exists for — delete the floor and
# that case passes vacuously, which is the regression this suite makes RED. The
# placeholder and missing-file cases are kept so the floor is not confused with
# the checks that precede it.
#
# The gate reads the baseline at the RELATIVE path
# apps/core/priv/eval/assistant_baseline.json, so each case runs the REAL gate
# from a sandbox CWD holding that structure — the real repo baseline is read
# once (the adaptive case below) but never written.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=lib/assert.sh
source "$HERE/lib/assert.sh"

GATE="$REPO_ROOT/scripts/check-assistant-promoted.sh"
REAL_BASELINE="$REPO_ROOT/apps/core/priv/eval/assistant_baseline.json"
assert_path_exists "$GATE" "the promotion gate script exists"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
EVAL_DIR="$SANDBOX/apps/core/priv/eval"
mkdir -p "$EVAL_DIR"
BASELINE="$EVAL_DIR/assistant_baseline.json"

run_gate() {
    OUT="$(cd "$SANDBOX" && bash "$GATE" 2>&1)"
    RC=$?
}

# ── the anti-vacuity floor: an empty baseline fails ───────────────────────────

printf '{}\n' > "$BASELINE"

test_case "an_empty_baseline_fails_the_floor" \
    "a baseline that exists but scores nothing is a refusal, not a pass"
run_gate
assert_exit_nonzero "$RC" "the empty baseline is refused"
assert_contains "$OUT" "records no scored eval dimension" "the floor names what is wrong"
assert_contains "$OUT" "This is a refusal, not a pass" "and says so plainly"
assert_not_contains "$OUT" "is promoted (not placeholder)" "it did NOT reach the OK line"

# ── the DISCRIMINATOR: placeholder:false but zero dimensions ──────────────────
#
# This clears the placeholder check (placeholder:false), so only the floor stands
# between it and a vacuous OK. Remove the floor and this case passes having proven
# nothing — which is the exact regression the suite exists to catch.
printf '{"dimensions": {}, "placeholder": false}\n' > "$BASELINE"

test_case "placeholder_false_but_empty_fails_the_floor" \
    "a baseline that clears the placeholder check yet scores nothing is still refused"
run_gate
assert_exit_nonzero "$RC" "a non-placeholder but empty baseline is refused"
assert_contains "$OUT" "records no scored eval dimension" "the floor — not the placeholder check — caught it"
assert_not_contains "$OUT" "PLACEHOLDER" "it passed the placeholder check, so that branch did not fire"
assert_not_contains "$OUT" "is promoted (not placeholder)" "and it did NOT reach the OK line"

# ── a truncated / malformed baseline fails ────────────────────────────────────

printf '{"dimensions": {' > "$BASELINE"

test_case "a_truncated_baseline_fails_the_floor" \
    "a half-written baseline scores nothing and is refused"
run_gate
assert_exit_nonzero "$RC" "the truncated baseline is refused"
assert_contains "$OUT" "records no scored eval dimension" "the floor catches a malformed file too"

# ── the placeholder check still fires (distinct from the floor) ───────────────

printf '{"placeholder": true}\n' > "$BASELINE"

test_case "the_dummy_placeholder_is_still_blocked" \
    "a placeholder:true baseline is blocked by the placeholder check, not the floor"
run_gate
assert_exit_nonzero "$RC" "the placeholder baseline is blocked"
assert_contains "$OUT" "still the dummy PLACEHOLDER" "the placeholder branch fired"
assert_not_contains "$OUT" "records no scored eval dimension" \
    "the placeholder check runs before the floor, so the floor message does not appear"

# ── a missing baseline fails ──────────────────────────────────────────────────

rm -f "$BASELINE"

test_case "a_missing_baseline_fails" "no baseline at all is a refusal"
run_gate
assert_exit_nonzero "$RC" "a missing baseline is refused"
assert_contains "$OUT" "no assistant eval baseline" "the gate says the file is absent"

# ── a real, populated placeholder:false baseline PASSES ───────────────────────
#
# The floor must not false-positive on a legitimate promotion. A synthetic
# baseline carrying real scored dimensions clears every check.
printf '{"dimensions": {"helpfulness": {"passed": 20, "total": 22}, "refusal": {"passed": 7, "total": 10}}, "placeholder": false}\n' \
    > "$BASELINE"

test_case "a_populated_non_placeholder_baseline_passes" \
    "a placeholder:false baseline with scored dimensions is promoted"
run_gate
assert_exit_zero "$RC" "a real, populated baseline is accepted"
assert_contains "$OUT" "is promoted (not placeholder)" "the gate reports the promotion"

# ── the ACTUAL repo baseline is classified correctly for whatever state it is in
#    ("the real placeholder:false baseline passes" — it is placeholder:false
#    today; if a dev resets it to the dummy set the gate must BLOCK, not pass) ──

if [[ -f "$REAL_BASELINE" ]]; then
    cp "$REAL_BASELINE" "$BASELINE"
    run_gate
    if grep -qE '"placeholder"[[:space:]]*:[[:space:]]*true' "$REAL_BASELINE"; then
        test_case "the_real_baseline_is_classified_the_dummy_placeholder" \
            "the committed baseline is the dummy set — the gate blocks it (not a vacuous pass)"
        assert_exit_nonzero "$RC" "a placeholder real baseline is blocked"
        assert_contains "$OUT" "still the dummy PLACEHOLDER" "via the placeholder branch"
    elif grep -qE '"total"[[:space:]]*:' "$REAL_BASELINE"; then
        test_case "the_real_placeholder_false_baseline_passes" \
            "the committed baseline is a real, scored promotion — the gate passes it"
        assert_exit_zero "$RC" "the real placeholder:false baseline passes"
        assert_contains "$OUT" "is promoted (not placeholder)" "the gate reports the promotion"
    else
        test_case "the_real_baseline_scores_nothing_and_is_refused" \
            "the committed baseline is non-placeholder but empty — the floor refuses it"
        assert_exit_nonzero "$RC" "an empty real baseline is refused by the floor"
        assert_contains "$OUT" "records no scored eval dimension" "via the anti-vacuity floor"
    fi
fi

summarise
