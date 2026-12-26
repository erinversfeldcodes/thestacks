#!/usr/bin/env bash
#
# Runs every shell suite under test/platform — the ones covering migration
# safety, squawk, the rollback path, the SLO gate, and deploy-stack retry.
#
# Called by `scripts/ci.sh` as the `platform` group, so `just ci platform`
# (or a bare `just ci`) is what runs these in anger. It stays directly
# runnable too: `bash test/platform/run_all.sh`.
#
# Every suite in this directory belongs in SUITES below. A suite that is
# present on disk but absent from the list is a suite nothing runs — which
# is how the three at the end of the list spent their first months.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

SUITES=(
    "$HERE/squawk_destructive_test.sh"
    "$HERE/extract_migration_sql_test.sh"
    "$HERE/lint_migrations_test.sh"
    "$HERE/migration_gate_syntax_test.sh"
    "$HERE/squawk_worktree_selection_test.sh"
    "$HERE/schema_diff_test.sh"
    "$HERE/ci_migration_safety_job_test.sh"
    "$HERE/probe_production_test.sh"
    "$HERE/idor_gate_test.sh"
    "$HERE/tracker_refs_gate_test.sh"
    "$HERE/script_wiring_test.sh"
    "$HERE/scheduled_dbt_refresh_test.sh"
    "$HERE/scheduled_core_jobs_test.sh"
    "$HERE/scheduled_duty_runner_test.sh"
    "$HERE/deploy_preview_gating_test.sh"
    "$HERE/wave_status_stack_guard_test.sh"
    "$HERE/axis_coverage_test.sh"
    "$HERE/campaign_residue_ledger_test.sh"
    "$HERE/rls_scope_gate_test.sh"
    "$HERE/session_expiry_forms_test.sh"
    "$HERE/effect_seam_gate_test.sh"
    "$HERE/exacttext_ratchet_test.sh"
    "$HERE/one_credential_derivation_test.sh"
    # The client-side half of the CSRF invariant. Its route-side twin is
    # `check-csrf-scope.sh`, which has no suite of its own — recorded rather
    # than quietly skipped.
    "$HERE/csrf_clients_gate_test.sh"
    "$HERE/sigpipe_hazard_gate_test.sh"
    "$HERE/cli_stub_provenance_test.sh"
    "$HERE/ci_gate_reachability_test.sh"
    "$HERE/guard_unbypassable_test.sh"
    "$HERE/status_after_substitution_test.sh"
    "$HERE/exclusion_tags_have_runners_test.sh"
    "$HERE/async_cache_clearing_test.sh"
    "$HERE/platform_suites_job_test.sh"
    "$HERE/check_slo_gate_test.sh"
    "$HERE/rollback_production_test.sh"
    "$HERE/parse_rollback_output_test.sh"
    "$HERE/rollback_action_composite_test.sh"
    "$HERE/deploy_production_workflow_test.sh"
    "$HERE/deploy_stack_retry_test.sh"
    "$HERE/deploy_stack_neon_lookup_test.sh"
    "$HERE/deploy_stack_eval_prereq_test.sh"
    "$HERE/deploy_stack_posture_test.sh"
    "$HERE/deploy_stack_prod_posture_execution_test.sh"
    "$HERE/deploy_stack_prod_guards_execution_test.sh"
    "$HERE/gate_fail_closed_test.sh"
    "$HERE/check_gate_floors_test.sh"
    "$HERE/promote_assistant_isolation_test.sh"
    "$HERE/check_assistant_promoted_test.sh"
    "$HERE/dbt_elixir_reference_test.sh"
    "$HERE/protojson_completeness_test.sh"
    "$HERE/breaking_suppressions_test.sh"
    "$HERE/api_only_is_skipped_test.sh"
    "$HERE/never_serialized_test.sh"
    "$HERE/workflow_health_test.sh"
    "$HERE/deployed_posture_test.sh"
    "$HERE/unbounded_sweeps_test.sh"
    "$HERE/storage_selection_test.sh"
    "$HERE/ports_wired_test.sh"
    "$HERE/sweep_preview_orphans_test.sh"
    "$HERE/decoder_coverage_test.sh"
    "$HERE/book_adapter_coverage_test.sh"
    "$HERE/error_token_spelling_test.sh"
    "$HERE/app_database_url_derivation_test.sh"
    "$HERE/log_shipper_config_test.sh"
    "$HERE/preview_names_test.sh"
    "$HERE/runtime_comment_freshness_test.sh"
    "$HERE/e2e_warmup_guard_test.sh"
    "$HERE/e2e_global_setup_guard_test.sh"
    "$HERE/e2e_global_setup_behavior_test.sh"
    "$HERE/e2e_auth_ceiling_handoff_test.sh"
    "$HERE/rate_limiter_bucket_drift_test.sh"
)

# ⛔ A PINNED COUNT — the floor the two guards below cannot be. They catch a file
# that joined no list (UNLISTED) and a list entry with no file (MISSING), but
# neither notices the array being TRUNCATED: delete the back half of SUITES and
# every survivor still runs and still prints "all platform suites PASSED" over a
# population nobody declared. A gate that reports a clean pass over an unread
# population is the exact shape `check-deployed-posture.sh` records as mandatory,
# retrofitted there from a real regression. The count changes only when someone
# adds or removes a suite — a reviewable decision; a silent shrink is not.
EXPECTED_SUITES=70
if [[ "${#SUITES[@]}" -ne "$EXPECTED_SUITES" ]]; then
    printf '# SUITE COUNT DRIFT: SUITES holds %d, EXPECTED_SUITES declares %d.\n' \
        "${#SUITES[@]}" "$EXPECTED_SUITES"
    printf '# Update EXPECTED_SUITES in the same change that adds or removes a suite, so a\n'
    printf '# truncated array is a failing diff rather than a quiet pass over the survivors.\n'
    exit 1
fi

# Fail loudly if a suite lands on disk without joining SUITES — otherwise the
# only symptom is a file nobody runs, and the whole point of this runner is
# that there is no such thing.
UNLISTED=""
for f in "$HERE"/*_test.sh; do
    [[ -e "$f" ]] || continue
    listed=0
    for s in "${SUITES[@]}"; do
        [[ "$s" == "$f" ]] && listed=1 && break
    done
    [[ $listed -eq 1 ]] || UNLISTED="${UNLISTED} $(basename "$f")"
done
if [[ -n "$UNLISTED" ]]; then
    printf '# UNLISTED SUITES (present in test/platform, absent from run_all.sh):%s\n' "$UNLISTED"
    printf '# Add them to SUITES, or delete them. A suite nothing runs is not a test.\n'
    exit 1
fi

# ⛔ AND THE MIRROR OF IT: an entry with no file. The check above catches a file
# that joined no list; this catches a list that outlived its file, which is what
# happens when a suite is deleted and SUITES is not.
#
# ⚠️ MEASURED 2026-11-07: deleting `credential_origin_gate_test.sh` left its
# entry here, and the symptom was a runner that printed
# `bash: …/credential_origin_gate_test.sh: No such file or directory`, emitted NO
# `# passed:` line for it, and then summed the remaining suites to
# "1697 passed, 0 failed" before announcing that one had FAILED. Both halves were
# true and the pair was unreadable: nothing in the per-suite output said which.
MISSING=""
for s in "${SUITES[@]}"; do
    [[ -f "$s" ]] || MISSING="${MISSING} $(basename "$s")"
done
if [[ -n "$MISSING" ]]; then
    printf '# MISSING SUITES (listed in run_all.sh, absent from disk):%s\n' "$MISSING"
    printf '# Remove them from SUITES. A listed suite that is not there exits non-zero\n'
    printf '# with no assertions, so the run fails while every suite reports 0 failed.\n'
    exit 1
fi

SUITE_TIMEOUT="${SUITE_TIMEOUT:-300}"
TIMEOUT_BIN="$(command -v timeout || command -v gtimeout || true)"
if [[ -z "$TIMEOUT_BIN" ]]; then
    # macOS ships neither; only the pinned nix shell puts coreutils on PATH.
    # Say so rather than degrade in silence — without it a wedged suite hangs
    # the gate with nothing on stdout to explain why.
    printf '# NOTE: no timeout/gtimeout on PATH — per-suite watchdog disabled.\n'
    printf '#       Run via the pinned shell (just run just ci platform) to keep it.\n'
fi

OVERALL=0
for s in "${SUITES[@]}"; do
    printf '\n######## %s ########\n' "$(basename "$s")"
    if [[ -n "$TIMEOUT_BIN" ]]; then
        rc=0
        "$TIMEOUT_BIN" "$SUITE_TIMEOUT" bash "$s" || rc=$?
        if [[ $rc -eq 124 ]]; then
            printf '# TIMED OUT after %ss — %s\n' "$SUITE_TIMEOUT" "$(basename "$s")"
        fi
        [[ $rc -eq 0 ]] || OVERALL=1
    elif ! bash "$s"; then
        OVERALL=1
    fi
done

printf '\n########################\n'
if [[ $OVERALL -eq 0 ]]; then
    printf '# all platform suites PASSED\n'
else
    printf '# at least one platform suite FAILED\n'
fi
exit "$OVERALL"
