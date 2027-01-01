set dotenv-load

# Start all available services for local development.
# Compiles Elm, runs migrations, then starts Phoenix (always),
# the vision sidecar (if apps/vision/app/main.py exists), and
# the scraper (if apps/scraper/src/main.rs exists).
# Opens http://localhost:3000 in your browser when ready.
# Press Ctrl-C to stop all processes.
dev:
    #!/usr/bin/env bash
    set -euo pipefail
    just db-create 2>/dev/null || true
    just db-migrate

    echo "==> Generating Ecto schemas from proto..."
    (cd apps/core && mix proto.sync)/..

    echo "==> Generating Elm proto decoders..."
    bash scripts/gen-elm-proto.sh

    echo "==> Building assets (Elm + CSS via esbuild)..."
    (cd apps/core/assets && npm run deploy)

    echo "==> Cleaning up stale dev processes..."
    lsof -ti :4000 | xargs kill -9 2>/dev/null || true
    lsof -ti :8000 | xargs kill -9 2>/dev/null || true
    pkill -f "stacks-scraper" 2>/dev/null || true
    sleep 0.5

    trap 'kill $(jobs -p) 2>/dev/null; exit 0' EXIT INT TERM

    echo "==> Starting Phoenix on http://localhost:4000"
    mix phx.server &

    if [ -f apps/vision/app/main.py ]; then
        if [ ! -f apps/vision/.venv/bin/uvicorn ]; then
            echo "==> Installing vision sidecar dependencies..."
            python3 -m venv apps/vision/.venv
            apps/vision/.venv/bin/pip install -q -r apps/vision/requirements.txt
        fi
        echo "==> Starting vision sidecar on http://localhost:8000"
        (cd apps/vision && .venv/bin/uvicorn app.main:app --reload --port 8000) &
    else
        echo "==> Vision sidecar not built yet — skipping (Phase 1D)"
    fi

    if [ -f apps/scraper/src/main.rs ]; then
        echo "==> Starting scraper"
        (cd apps/scraper && cargo run) &
    else
        echo "==> Scraper not built yet — skipping (Phase 2)"
    fi

    echo ""
    echo "    The Stacks is running at http://localhost:4000"
    echo "    Press Ctrl-C to stop."
    echo ""
    sleep 1 && open http://localhost:4000 &
    wait

# Bootstrap the full development environment (idempotent)
setup:
    bash setup.sh

# Make a fresh git worktree buildable (idempotent). Run it from INSIDE the
# worktree. Materialises the LFS textures (pointer files otherwise get bundled
# into the assets), copies the untracked state a worktree does not inherit —
# .env, the proto-generated gen/ tree, the esbuild index.html — then runs
# deps.get, seeds e2e/node_modules, and runs all FIVE codegen targets, and
# verifies there is no drift. A no-op in the main checkout. Agents building in
# worktrees should run this first, instead of rediscovering the steps by hand.
bootstrap-worktree *ARGS:
    bash scripts/bootstrap-worktree.sh {{ARGS}}

# Install git hooks and ensure Claude Code hook scripts are executable.
# Claude Code hooks (.claude/settings.json) activate automatically — this
# just ensures execute bits are set after a fresh clone.
install-hooks:
    bash scripts/install-hooks.sh

# Install or update flyctl from GitHub releases (superfly/homebrew-tap is abandoned)
install-flyctl:
    bash scripts/install-flyctl.sh

# Check if flyctl update is available
check-flyctl:
    bash scripts/install-flyctl.sh --check

# Run every CI check locally in CI order (sequential, all groups)
# Optionally pass group names to run a subset: just ci elixir dbt
ci *GROUPS:
    scripts/ci.sh {{GROUPS}}

# Run a GitHub Actions job locally via act (requires Docker).
# Usage: just act test-elixir
act JOB:
    act -j {{JOB}}

# Install Python dev dependencies (pytest, ruff, mypy, pip-audit, etc.)
install-python-dev:
    cd apps/vision && .venv/bin/pip install -r requirements-dev.txt

# Run all tests
test: test-elixir test-elm test-rust test-python test-dbt

# Fail if the flake's Elixir/OTP has drifted from .versions.
version-drift:
    scripts/check-version-drift.sh

# Full pre-merge verification gate — run before requesting reviews.
# Covers lint, tests, proto drift, dbt models, dbt-checkpoint quality, and Elm lint+tests.
verify: version-drift lint-elixir test-elixir lint-elm test-elm lint-proto proto-sync-check test-dbt lint-dbt

# Elixir tests
test-elixir:
    scripts/test-elixir.sh

# Elm tests
test-elm:
    scripts/test-elm.sh

# Rust tests
test-rust:
    scripts/test-rust.sh

# Python tests
test-python:
    scripts/test-python.sh

# Run the vision sidecar Atheris fuzz target against the seed corpus (all platforms)
# Pass -- -atheris_runs=N to run the full fuzzer (Linux + atheris installed only)
# atheris lives in requirements-fuzz.txt rather than requirements-dev.txt
# (it doesn't compile on Python 3.12 — see the comment in -dev.txt). When
# ARGS includes `-atheris_runs=*`, ensure atheris is in the venv first.
fuzz-vision *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ " {{ARGS}} " == *"-atheris_runs="* ]]; then
        apps/vision/.venv/bin/pip install -q -r apps/vision/requirements-fuzz.txt
    fi
    cd apps/vision && PYTHONPATH=. VISION_ENVIRONMENT=test .venv/bin/python tests/fuzz_image_input.py {{ARGS}}

# Run all linters (check only — no modifications)
lint: lint-elixir lint-elm lint-rust lint-python lint-proto lint-sql lint-dbt

# Elixir lint
lint-elixir:
    scripts/lint-elixir.sh

# Elm lint
lint-elm:
    scripts/lint-elm.sh

# Rust lint
lint-rust:
    scripts/lint-rust.sh

# Python lint
lint-python:
    scripts/lint-python.sh

# Protobuf lint
lint-proto:
    scripts/lint-proto.sh

# SQL lint
lint-sql:
    scripts/lint-sql.sh

# dbt-checkpoint quality gates (requires dbt/target/manifest.json)
lint-dbt:
    scripts/lint-dbt.sh

# Generate Elm proto decoders from .proto files
gen-elm-proto:
    scripts/gen-elm-proto.sh

# Check Elm proto decoders are up to date (CI)
gen-elm-proto-check:
    scripts/gen-elm-proto.sh --check

# Auto-fix all fixable lint and formatting issues
format:
    scripts/format.sh

# Create database
db-create:
    mix ecto.create

# Run database migrations
db-migrate:
    mix ecto.migrate

# Verify all migrations are reversible
db-rollback-check:
    mix ecto.rollback --all --quiet && mix ecto.migrate --quiet

# Reset database (drop + create + migrate + seed)
# Seeds are run explicitly here because Mix alias chaining doesn't reliably
# start the full application context needed by Repo.insert_all.
db-reset:
    mix ecto.reset
    mix run apps/core/priv/repo/seeds.exs

# Regenerate all FIVE proto codegen targets and verify no drift remains.
#
# Run this in the MAIN checkout after merging anything that touched a .proto file.
# Most generated artefacts are gitignored, so a stale tree looks clean in `git status`
# and only announces itself as a gate failure — in three groups at once, since the
# Elixir and Python suites compile against the stale code.
#
# `just bootstrap-worktree` does this for a worktree; this is the main-checkout door.
regen-proto:
    bash scripts/regen-proto.sh

# Regenerate every target after a .proto change, then name the steps codegen CANNOT do.
#
# Added 2026-07-28 after adding five proto fields cost three separate gate failures in one
# day: `mix proto.sync` writes the Ecto schema, the dbt model and the migration, but four
# follow-ons are hand-written and each fails in a different place — one of them silently.
#
# The codegen itself is `regen-proto` — one list of generators, so this recipe cannot
# fall behind it. (It did: this used to run four of the five, omitting the Python
# target — and the Python target is the one that then failed a `just ci` run.)
proto-sync-all: regen-proto
    #!/usr/bin/env bash
    set -euo pipefail

    echo ""
    echo "==> Codegen done. Four things it CANNOT do for you:"
    echo ""
    echo "  1. CAST THE FIELD  — changesets here are hand-written on purpose, so a new"
    echo "     column is NOT writable until you add it to the cast list. Dropping a field"
    echo "     is SILENT: no error, the column just stays nil."
    echo "       guarded by: apps/core/test/stacks/changeset_field_coverage_test.exs"
    echo ""
    echo "  2. DECIDE ON THE FACTORY — set the field, or skip-list it with a reason."
    echo "       guarded by: apps/core/test/stacks/factory_proto_validation_test.exs"
    echo ""
    echo "  3. DESCRIBE IT FOR dbt — add the column to dbt/models/staging/sources.yml."
    echo "       guarded by: just lint-dbt  (source-has-all-columns)"
    echo ""
    echo "  4. COMMENT IT FOR buf — every field needs its own comment, not a shared block."
    echo "       guarded by: buf lint proto/"
    echo ""
    echo "  All four are gates, so nothing ships broken — but 1 is the one that fails"
    echo "  silently at RUNTIME if its test is not run. Finish with: just run just verify"

# Run Playwright E2E tests (requires just dev to be running on :4000/:4001)
test-e2e:
    cd e2e && npm test

# Run dbt run + test (staging layer only)
# Resets the DB, loads Ecto seeds, then validates dbt staging models.
test-dbt:
    scripts/test-dbt.sh

# Security scans (SAST + secrets + deps + IaC)
test-security:
    scripts/security.sh

# Lint protobuf schemas (alias for lint-proto)
buf-lint:
    scripts/lint-proto.sh

# Generate code from protobuf schemas
buf-generate:
    buf generate proto/

# Generate Ecto schemas + dbt models from proto definitions
proto-sync:
    cd apps/core && mix proto.sync

# Check proto-to-schema drift (CI mode — no writes)
proto-sync-check:
    cd apps/core && mix proto.sync --check

# Run E2E tests with service lifecycle management
test-e2e-ci:
    scripts/test-e2e.sh

# Check licence compliance
check-licenses:
    scripts/check-licenses.sh

# Does every API route have a client that calls it? Runs inside lint-elixir too.
#   just check-route-clients             # the gate, as CI runs it
#   just check-route-clients --report    # every route, its call site, and how it matched
check-route-clients *ARGS:
    @bash scripts/check-route-clients.sh {{ARGS}}

# Score the deployed vision model against the labelled corpus.
#
# Needs a live vision service: pass the URL, or export VISION_SERVICE_URL. Without
# one the task SKIPS and says so — which is honest locally and useless as a gate,
# so the deploy path sets EVAL_VISION_REQUIRED=1 to turn that skip into a failure.
#
#   just eval-vision <url>            # score against the baseline
#   just eval-vision <url> --record   # pin today's score as the new baseline
eval-vision URL="" *ARGS:
    # ⛔ Through `just run`, never bare. A non-interactive shell gets neither
    # direnv nor nix on PATH, so a bare `mix` silently falls back to a SYSTEM
    # Elixir — and compiling `_build` with one toolchain then loading those
    # beams under the pinned one corrupts it (`corrupt atom table` on core
    # modules). This recipe is the one place a reader would copy the
    # invocation from.
    @VISION_SERVICE_URL="{{ if URL == "" { env_var_or_default("VISION_SERVICE_URL", "") } else { URL } }}" just run mix eval.vision {{ARGS}}

# Verify and PREPARE the writing-assistant data-artifact promote (shared voice
# adapter + craft index) from preview to prod: a gated step, decoupled from the
# code deploy. Prod resolves ONLY prod-scoped artifacts; the eval must meet-or-
# exceed the recorded baseline. The adapter flip itself is the owner-run `modal
# run` step this prints — not executed here; the previous adapter is snapshotted
# as a MANUAL rollback target (no automatic roll-back to previous weights).
#
#   just promote-assistant --production         # the owner's launch promote
#   just promote-assistant                      # rehearse against preview scope
#   just promote-assistant --production --check-isolation   # assertions only, no stack
promote-assistant *ARGS:
    @bash scripts/promote-assistant-artifacts.sh {{ARGS}}

# Score the blog post-book association pass against its labelled corpus.
#
# ⛔ REPLAY BY DEFAULT — no provider, no GPU, no network. The corpus holds a
# recorded model response per post, so this scores OUR half: the decoder, the id
# mapping, the de-duplication, the refusal of books that are not in the
# catalogue. That is the half that broke in production twice (an unstripped
# Markdown fence, and a 500-character cap cutting the JSON mid-object) and
# neither needed a model to find.
#
#   just eval-associations                    # the whole corpus
#   just eval-associations --stratum fence    # one stratum
#   just eval-associations --verbose          # every item
eval-associations *ARGS:
    @just run mix eval.associations {{ARGS}}

# Lint changed migrations with squawk
squawk:
    scripts/security-squawk.sh

# Run deployed-only tests against a preview stack (requires DATABASE_URL + BASE_URL)
test-deployed:
    bash scripts/test-deployed.sh

# Deploy ephemeral preview + run E2E against it + destroy
deploy-preview:
    scripts/deploy-preview.sh

# ── Pinned-toolchain runner ───────────────────────────────────────────────────
# Run ANY command inside the pinned Nix dev shell (Elixir 1.18.4 / OTP 27).
#
# WHY THIS EXISTS: shells WITHOUT direnv active — git hooks, CI, and AI coding
# agents whose non-interactive Bash never triggers `.envrc` — fall back to a
# SYSTEM Elixir (e.g. Homebrew 1.18/1.19/OTP 28). Compiling `_build` with the
# system toolchain and then loading those beams under the flake toolchain (as
# CI does via `nix develop`) corrupts `_build` ("corrupt atom
# table" on core modules, stale/again-missing dialyzer PLTs). The fix is to run
# every Elixir/mix/iex command — and the `verify`/`ci` recipes — through the SAME
# pinned shell. Examples:
#   just run mix test
#   just run mix dialyzer
#   just run just verify
#   just run just ci
run *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    export PATH="/nix/var/nix/profiles/default/bin:${HOME}/.nix-profile/bin:${PATH}"
    if [[ -n "${STACKS_DEV_SHELL:-}" ]]; then
        exec {{ARGS}}
    fi
    if ! command -v nix >/dev/null 2>&1; then
        echo "ERROR: nix not found (looked on PATH + /nix/var/nix/profiles/default/bin)." >&2
        echo "Install Nix, or run from a direnv-activated shell, before using 'just run'." >&2
        exit 1
    fi
    exec nix develop --command {{ARGS}}

# Diagnose the Elixir toolchain: does the bare shell match the pinned dev shell?
# If they differ, do NOT run bare `mix` — use `just run mix ...` (see `just run`).
doctor:
    #!/usr/bin/env bash
    set -uo pipefail
    echo "bare-shell elixir:   $(elixir --version 2>/dev/null | tail -1 || echo 'not found')"
    export PATH="/nix/var/nix/profiles/default/bin:${HOME}/.nix-profile/bin:${PATH}"
    if command -v nix >/dev/null 2>&1; then
        pinned="$(nix develop --command elixir --version 2>/dev/null | tail -1)"
        echo "pinned (nix) elixir: ${pinned}"
        if [[ "$(elixir --version 2>/dev/null | tail -1)" != "${pinned}" ]]; then
            echo "MISMATCH: run Elixir tooling via 'just run …' (never bare mix) to avoid corrupting _build."
        else
            echo "OK: bare shell matches the pinned toolchain."
        fi
    else
        echo "nix: NOT found — bare 'mix' will use the system toolchain; prefer 'just run' once nix is available."
    fi

# Bundle every open Dependabot PR into ONE combined branch + one PR, so the
# expensive post-merge checks (perf gate, prod deploy) run a single time instead
# of once per PR. Cherry-picks each PR onto a fresh branch off main (linear
# history → the combined PR can be rebase-merged, no squash needed). Bumps that
# touch different files combine cleanly; same-file lockfile conflicts are skipped
# and listed in the PR body — re-run this after the combined PR merges, or merge
# those few by hand. After merging the combined PR, run:
#   just close-dependabot-prs <combined-pr-number>
combine-dependabot:
    #!/usr/bin/env bash
    set -euo pipefail
    BASE="${DEPENDABOT_BASE:-main}"
    COMBINE_BRANCH="combined-deps"

    if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
        echo "ERROR: uncommitted tracked changes — commit or stash before combining (untracked files are fine)." >&2
        exit 1
    fi
    ORIG="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse HEAD)"
    trap 'git switch "$ORIG" >/dev/null 2>&1 || true' EXIT

    echo "==> Collecting open Dependabot PRs..."
    # while-read rather than mapfile: macOS ships bash 3.2, which lacks it.
    ROWS=()
    while IFS= read -r _row; do
        [[ -n "$_row" ]] && ROWS+=("$_row")
    done < <(gh pr list --state open --json number,headRefName,title,author -L 200 \
        --jq '.[] | select(.author.login=="app/dependabot") | "\(.number)\t\(.headRefName)\t\(.title)"')
    if [[ ${#ROWS[@]} -eq 0 ]]; then echo "No open Dependabot PRs — nothing to combine."; exit 0; fi
    echo "    Found ${#ROWS[@]} Dependabot PR(s)."

    echo "==> Rebuilding '${COMBINE_BRANCH}' from origin/${BASE}..."
    git fetch --quiet origin "$BASE"
    git switch -C "$COMBINE_BRANCH" "origin/${BASE}"

    included=(); skipped=()
    for row in "${ROWS[@]}"; do
        num="${row%%$'\t'*}"; rest="${row#*$'\t'}"
        branch="${rest%%$'\t'*}"; title="${rest##*$'\t'}"
        printf '==> #%s (%s): ' "$num" "$branch"
        if ! git fetch --quiet origin "$branch" 2>/dev/null; then
            echo "fetch failed — skipped"; skipped+=("#${num} — ${title} (fetch failed)"); continue
        fi
        if git cherry-pick "origin/${BASE}..origin/${branch}" >/dev/null 2>&1; then
            echo "picked"; included+=("#${num}")
        else
            git cherry-pick --abort >/dev/null 2>&1 || true
            echo "conflict — skipped"; skipped+=("#${num} — ${title} (conflict)")
        fi
    done

    if [[ ${#included[@]} -eq 0 ]]; then
        echo "Nothing cherry-picked cleanly — leaving nothing to push." >&2
        exit 1
    fi

    echo "==> Pushing '${COMBINE_BRANCH}'..."
    git push --force origin "$COMBINE_BRANCH"

    nums="${included[*]//#/}"   # bare PR numbers, space-separated
    body="Combines $(IFS=' '; echo "${included[*]}") into one PR so the post-merge checks run once instead of per-PR."$'\n\n'"## Included"$'\n'"$(printf '%s\n' "${included[@]}" | sed 's/^/- /')"$'\n'
    if [[ ${#skipped[@]} -gt 0 ]]; then
        body+=$'\n'"## Skipped (same-file conflicts — NOT in this PR; merge individually or re-run \`just combine-dependabot\` after this merges)"$'\n'"$(printf '%s\n' "${skipped[@]}" | sed 's/^/- /')"$'\n'
    fi
    body+=$'\n'"After merging this PR: \`just close-dependabot-prs <this-pr-number>\`"
    body+=$'\n\n'"<!-- combined-includes: ${nums} -->"

    existing="$(gh pr list --head "$COMBINE_BRANCH" --state open --json number --jq '.[0].number' 2>/dev/null || true)"
    if [[ -n "$existing" ]]; then
        gh pr edit "$existing" --body "$body" >/dev/null
        echo "==> Updated combined PR #${existing}  (included ${#included[@]}, skipped ${#skipped[@]})"
    else
        gh pr create --base "$BASE" --head "$COMBINE_BRANCH" \
            --title "chore(deps): combined Dependabot updates" --body "$body"
        echo "==> Opened combined PR  (included ${#included[@]}, skipped ${#skipped[@]})"
    fi

# Close every open Dependabot PR after the combined PR has merged.
# Usage: just close-dependabot-prs 250
# Refuses unless PR 250 is actually merged, so you never drop unmerged updates.
close-dependabot-prs COMBINED:
    #!/usr/bin/env bash
    set -euo pipefail
    merged="$(gh pr view {{COMBINED}} --json merged --jq .merged 2>/dev/null || echo false)"
    if [[ "$merged" != "true" ]]; then
        echo "ERROR: PR #{{COMBINED}} is not merged yet — refusing to close Dependabot PRs." >&2
        exit 1
    fi
    body="$(gh pr view {{COMBINED}} --json body --jq .body)"
    nums="$(printf '%s\n' "$body" | grep -oE 'combined-includes:[0-9 ]+' | head -1 | sed 's/combined-includes://')"
    if [[ -z "${nums// /}" ]]; then
        echo "ERROR: no 'combined-includes' marker in PR #{{COMBINED}} — was it made by 'just combine-dependabot'?" >&2
        exit 1
    fi
    for n in $nums; do
        gh pr close "$n" --delete-branch \
            --comment "Superseded by combined Dependabot PR #{{COMBINED}} (merged). Closed to avoid a redundant post-merge run." \
            && echo "closed #$n"
    done
    echo "Done. Any Dependabot PRs left open were NOT in the bundle (conflicts) — handle those separately."

# Regenerate the hash-pinned vision lockfiles from requirements.txt INSIDE the
# runtime image (python:3.14-slim) so resolution + hashes match production
# exactly. requirements.txt / requirements-dev.txt stay the human-edited source
# (Dependabot watches them); run this after any bump so the locks don't drift.
lock-vision:
    #!/usr/bin/env bash
    set -euo pipefail
    docker run --rm -v "$PWD":/repo -w /repo python:3.14-slim bash -c '
      set -e
      pip install --quiet --root-user-action=ignore --require-hashes -r .github/requirements/pip-tools.txt
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file apps/vision/requirements.lock apps/vision/requirements.txt
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file apps/vision/requirements-dev.lock \
        apps/vision/requirements.txt apps/vision/requirements-dev.txt
    '
    echo "Regenerated apps/vision/requirements.lock + requirements-dev.lock"

# Regenerate the hash-pinned locks the workflows and scripts install with
# --require-hashes: modal + pyyaml (.github/requirements/), the scheduled dbt
# refresh (dbt/requirements.lock), and the MCP server (scripts/mcp/). Compiled
# in python:3.12-slim — the runners' python — for the same reason lock-vision
# compiles in its canonical container: resolving elsewhere can change the
# transitive set through environment markers. The .in / .txt sources stay the
# human-edited files; run this after any bump so the locks don't drift.
lock-workflow-pips:
    #!/usr/bin/env bash
    set -euo pipefail
    docker run --rm -v "$PWD":/repo -w /repo python:3.12-slim bash -c '
      set -e
      pip install --quiet --root-user-action=ignore --require-hashes -r .github/requirements/pip-tools.txt
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file .github/requirements/modal.txt .github/requirements/modal.in
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file .github/requirements/platform-suites.txt .github/requirements/platform-suites.in
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file dbt/requirements.lock dbt/requirements.txt
      pip-compile --quiet --generate-hashes --allow-unsafe --strip-extras \
        --output-file scripts/mcp/requirements.lock scripts/mcp/requirements.txt
    '
    echo "Regenerated modal.txt, platform-suites.txt, dbt/requirements.lock, scripts/mcp/requirements.lock"

# Local observability stack: VictoriaMetrics + anonymous
# Grafana so you can SEE the public dashboards populate with real data. Run
# alongside Phoenix started with METRICS_SCRAPE_TOKEN=local-dev-metrics-token.
# Grafana (no login): http://localhost:3010 · VictoriaMetrics: http://localhost:8428
observe:
    docker compose -f infra/local-observability/docker-compose.yml up

# Stop + remove the local observability stack (keeps the vm-data volume).
observe-down:
    docker compose -f infra/local-observability/docker-compose.yml down

# On the same images/Dockerfiles prod runs, so the pipeline mechanisms can be
# proven on a laptop — a pushed metric reaching the public /metrics page, a
# scrape reaching a database row. Ingestion is PUSH here, matching prod, which
# is what makes it a proof rather than a demo; `just observe` scrapes instead,
# and the two cannot run together because both bind 8428.
#
# Phoenix and the Rust scraper run natively beside it — see docs/local-full-stack.md.
# Grafana (no login): http://localhost:3010 · VictoriaMetrics: http://localhost:8428
#
# Bring up the local full-stack profile: VictoriaMetrics + Grafana + SearXNG.
local-stack-up:
    #!/usr/bin/env bash
    set -euo pipefail
    # SearXNG's Dockerfile COPYs a rendered settings file that never lands in
    # git (it carries the secret). Prod renders it in deploy-stack.sh; render it
    # here too, or the build fails on a missing COPY source.
    sed "s|__SEARXNG_SECRET_KEY__|${SEARXNG_SECRET_KEY:-local-dev-searxng-secret}|g" \
        deploy/searxng/settings.yml > deploy/searxng/settings.rendered.yml
    trap 'rm -f deploy/searxng/settings.rendered.yml' EXIT
    docker compose -f deploy/local/docker-compose.yml up -d --build
    docker compose -f deploy/local/docker-compose.yml ps

# Keeps the vm-data volume, so a metric pushed before lunch is still queryable
# after it.
#
# Stop + remove the local full-stack profile.
local-stack-down:
    docker compose -f deploy/local/docker-compose.yml down

# Dashboard RENDER gate: evaluates
# EVERY dashboard panel's real PromQL against a live VictoriaMetrics (seeded with
# synthesized well-formed data) and fails on any blank panel or malformed query.
# Deterministic; complements the CI preview VM emission smoke (real emission fidelity).
render-gate:
    docker compose -f infra/local-observability/docker-compose.yml up -d
    scripts/dashboard-render-gate.sh

# Is a staff-campaign wave actually done? Reads plans/<slug>-state.json and refuses
# unbacked completion claims (no issue file, open DoD boxes, a wave "done" with open
# items). Exists because campaign-level completion used to be prose an agent asserted
# and a human had to challenge — twice, wrongly. Ask the tree, not the agent.
#   just wave-status                          # newest campaign
#   just wave-status <campaign-slug>
#   just wave-status <campaign-slug> --next
wave-status *ARGS:
    @bash scripts/wave-status.sh {{ARGS}}

# Residual-findings sweep: open residue-ledger rows, not_started campaign items,
# and DoD residue phrases citing no follow-up number. Reading aid for a campaign's
# Stage 0 (the frame must absorb any row whose due_when is satisfied). Exists
# because the 2026-08 retro showed findings recorded as prose get lost — detection
# was never the weak link, retention was.
campaign-residue:
    @bash scripts/campaign-residue.sh

# Run the project-tools MCP server's own test suite. These tests existed for
# months with NO caller anywhere — green by definition, catching nothing.
test-mcp:
    # NOT piped. A just recipe line runs under `sh -cu` with no `pipefail`, so
    # piping to `tail` made the recipe exit with tail's status: the suite printed
    # its failure and `just test-mcp` reported success. Trimming the output was
    # never worth reporting the opposite of the result.
    @bash scripts/test-mcp.sh

# Lint ONE migration file through squawk with the project's config — the
# manual sibling of the security-squawk CI gate, for trying a migration
# before committing it.
squawk-migration file:
    @bash scripts/security-squawk-test-wrapper.sh {{file}}

# Regenerate the WebGL bookshelf textures/concept art (writes into the repo;
# needs Replicate credentials). Occasional art tooling, not a build step.
gen-textures:
    @python3 scripts/generate-textures.py
