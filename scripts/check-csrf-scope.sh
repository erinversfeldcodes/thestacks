#!/usr/bin/env bash
# The CSRF counter's declared scope must match the router's actual population.
#
# ⛔ WHY THIS EXISTS. The counter's own documentation says it covers "83 of 91
# state-changing routes", and the decision to turn enforcement on is a reading
# of that counter. **A scope figure is the denominator of that reading**, and a
# denominator in prose beside a router that changes is the rot this repository
# keeps recording: a route added tomorrow makes the claim false, nothing fails,
# and a zero on `absent_header` goes on being read as "every write is proven".
#
# ⚖️ So the numbers are derived from `router.ex` and compared to the numbers the
# module declares. A new state-changing route moves the total and this gate says
# so; a new EXEMPT one has to be exempted on purpose.
#
# ⚠️ WHAT IT DOES NOT CHECK: whether each route is correctly classified as
# browser-driven or server-to-server. That is a judgement about the caller, and
# the gate deliberately makes no attempt at it — it checks that the population
# is what the counter claims, so a change to it cannot pass unnoticed.
#
# ⛔ A COUNT IS NOT A SET, which is why the manifest exists. Until 2026-10-28
# this gate compared only the four totals, so moving one route out of `:api`
# while adding another kept 83 = 83 and passed — the population changed and the
# denominator did not notice. This project's own rule is that a count must have
# its member list on disk, and now it does.
#
# USAGE
#   check-csrf-scope.sh            # check the counts AND the manifest
#   check-csrf-scope.sh --write    # regenerate docs/csrf-scope.generated.md
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

ROUTER="apps/core/lib/core_web/router.ex"
COUNTER="apps/core/lib/stacks_web/plugs/csrf_counter.ex"
METRICS="apps/core/lib/core/prom_ex/plugins/stacks.ex"

for f in "$ROUTER" "$COUNTER" "$METRICS"; do
    if [[ ! -f "$f" ]]; then
        echo "FAIL: $f not found, so this gate cannot look." >&2
        exit 1
    fi
done

# ⛔ DECLARED, not derived from the file it checks. These are the figures the
# counter's documentation and the metric's description state, and the whole
# point is to compare them against the router — so reading them out of the
# counter would make the gate agree with itself.
# 100 → 101 / 90 → 91 on 2026-12-05: POST /api/blog/assistant/warmup — the blog
# editor's dialogue warm-up — is a new state-changing, CSRF-in-scope route (same
# authenticated+consent pipeline as chat/nudge), so both totals rise by one.
# 99 → 100 / 89 → 90 earlier in 2026-12: DELETE /api/writing-assistant/sessions/:id,
# the author's session-management delete, on that same authenticated+consent pipeline,
# the other +1 each; the full move across the range is 99 → 101 / 89 → 91 (two routes).
# 101 → 102 / 91 → 92 on 2026-12-11: POST /api/admin/craft-knowledge — the owner's
# shared craft-knowledge ingest, on the :api pipeline (admin_owner), so it is a new
# state-changing CSRF-in-scope route and both totals rise by one.
EXPECTED_STATE_CHANGING=102
EXPECTED_PARTNER=4
EXPECTED_TEST_HELPERS=6
EXPECTED_IN_SCOPE=92

MANIFEST="docs/csrf-scope.generated.md"
MODE="${1:-check}"
MODE="${MODE#--}"

python3 - "$ROUTER" "$COUNTER" "$METRICS" \
    "$EXPECTED_STATE_CHANGING" "$EXPECTED_PARTNER" "$EXPECTED_TEST_HELPERS" "$EXPECTED_IN_SCOPE" \
    "$MANIFEST" "$MODE" <<'PY'
import re
import sys

router_path, counter_path, metrics_path = sys.argv[1:4]
expected_total, expected_partner, expected_helpers, expected_scope = map(int, sys.argv[4:8])
manifest_path, mode = sys.argv[8:10]

router = open(router_path, encoding="utf-8").read()
UNSAFE = ("post", "put", "patch", "delete")

scope_stack, pipes_stack, routes = [], [], []
for raw in router.split("\n"):
    line, indent = raw.strip(), len(raw) - len(raw.lstrip())
    m = re.match(r'scope\s+"([^"]*)"', line)
    if m:
        scope_stack = [s for s in scope_stack if s[0] < indent] + [(indent, m.group(1))]
        pipes_stack = [p for p in pipes_stack if p[0] < indent]
        continue
    m = re.match(r"pipe_through\s+\[?([^\]]*)\]?", line)
    if m:
        pipes_stack = [p for p in pipes_stack if p[0] < indent] + [
            (indent, re.findall(r":([a-z_]+)", m.group(1)))
        ]
        continue
    m = re.match(r"(" + "|".join(UNSAFE) + r')\s+"([^"]*)"', line)
    if m:
        routes.append(
            (
                m.group(1).upper(),
                "".join(s for _, s in scope_stack if s) + m.group(2),
                tuple(sorted({p for _, ps in pipes_stack for p in ps})),
            )
        )

# ⚠️ Keyed on the PIPELINE, not the path. Deriving the partner exemption from
# `/partner` in the route path gave 7 and wrongly exempted three browser-driven
# routes — a public registration form and the two admin approve/reject clicks,
# which are exactly the cross-site targets CSRF exists for. An exemption must
# name the property that makes it safe (an Argon2 key and no cookie), not a
# string that correlates with it today.
partner = [r for r in routes if "partner_auth" in r[2]]
helpers = [r for r in routes if "rate_limit_e2e_helper" in r[2] or "/api/test/" in r[1]]
exempt_paths = {r[1] for r in partner} | {r[1] for r in helpers}
in_scope = [r for r in routes if r[1] not in exempt_paths]


def manifest_lines():
    """One line per state-changing route, with what exempts it if anything."""
    out = [
        "# CSRF scope — GENERATED by scripts/check-csrf-scope.sh, do not hand-edit",
        "#",
        "# Every state-changing route in the router, and whether the CSRF counter and",
        "# enforcer see it. Regenerate with `scripts/check-csrf-scope.sh --write`, and",
        "# read the diff before committing it: a route moving from `in-scope` to",
        "# `exempt` is a security decision, and the whole reason this file is checked in",
        "# is so that decision shows up in a diff rather than in a total that still says",
        "# 83.",
        "",
    ]
    by_id = {}
    for method, path, pipes in routes:
        if path in {r[1] for r in partner}:
            status = "exempt:partner_auth"
        elif path in {r[1] for r in helpers}:
            status = "exempt:test_helper"
        else:
            status = "in-scope"
        by_id["%s %s" % (method, path)] = status
    for key in sorted(by_id):
        out.append("%-7s %s" % (by_id[key], key))
    return out


manifest = "\n".join(manifest_lines()) + "\n"

if mode == "write":
    open(manifest_path, "w", encoding="utf-8").write(manifest)
    print("WROTE %s (%d route(s))" % (manifest_path, len(routes)))
    raise SystemExit(0)

try:
    on_disk = open(manifest_path, encoding="utf-8").read()
except FileNotFoundError:
    print("FAIL: %s is missing." % manifest_path, file=sys.stderr)
    print(
        "      The member list is the half a count cannot give you. Generate it with\n"
        "      `scripts/check-csrf-scope.sh --write` and commit it.",
        file=sys.stderr,
    )
    raise SystemExit(1)

if on_disk != manifest:
    want = [l for l in manifest.splitlines() if not l.startswith("#") and l.strip()]
    got = [l for l in on_disk.splitlines() if not l.startswith("#") and l.strip()]
    added = [l for l in want if l not in got]
    removed = [l for l in got if l not in want]
    print("FAIL: the router's state-changing routes no longer match %s" % manifest_path, file=sys.stderr)
    for l in removed:
        print("  - %s" % l, file=sys.stderr)
    for l in added:
        print("  + %s" % l, file=sys.stderr)
    print(
        "\n⛔ A COUNT WOULD NOT HAVE CAUGHT THIS if the same number of routes left and\n"
        "arrived, or if one moved between in-scope and exempt. Read the lines above as a\n"
        "security decision: a route becoming `exempt` stops being CSRF-checked.\n"
        "\n"
        "If the change is intended: `scripts/check-csrf-scope.sh --write`, then commit\n"
        "the manifest with the change that caused it.",
        file=sys.stderr,
    )
    raise SystemExit(1)

# ⛔ A floor on what was READ. A router walk that stopped matching would report
# zero of everything and the equality checks below would all fail — which is
# loud, but for the wrong reason. This names the cause instead.
if len(routes) < 50:
    print(
        f"FAIL: parsed only {len(routes)} state-changing route(s) from {router_path}.",
        file=sys.stderr,
    )
    print(
        "      A verdict over a corpus this small is the walk having drifted from the\n"
        "      router, not the router having shrunk. Fix the parse before trusting any\n"
        "      count below.",
        file=sys.stderr,
    )
    raise SystemExit(1)

problems = []
for label, got, want in [
    ("state-changing routes", len(routes), expected_total),
    ("partner_auth routes", len(partner), expected_partner),
    ("/api/test/* helpers", len(helpers), expected_helpers),
    ("routes in the counter's scope", len(in_scope), expected_scope),
]:
    if got != want:
        problems.append((label, got, want))

# ⚠️ The arithmetic has to hold too, or the four numbers could each be updated
# to match a wrong total.
if len(routes) - len(exempt_paths) != len(in_scope):
    problems.append(("total minus exempt", len(routes) - len(exempt_paths), len(in_scope)))

# ⚠️ And the figure must actually appear where the counter claims it. A gate
# that checked only the router would pass while the documentation said 70.
for path in (counter_path, metrics_path):
    text = open(path, encoding="utf-8").read()
    if f"{expected_scope} of {expected_total}" not in text:
        problems.append((f"the phrase '{expected_scope} of {expected_total}' in {path}", 0, 1))

if problems:
    print("FAIL: the CSRF counter's declared scope does not match the router:", file=sys.stderr)
    for label, got, want in problems:
        print(f"  {label}: found {got}, declared {want}", file=sys.stderr)
    print(
        "\n⛔ This figure is the DENOMINATOR of the decision to turn enforcement on. A\n"
        "zero on `absent_header` over a population nobody has stated is the shape this\n"
        "project has twice mistaken for coverage.\n"
        "\n"
        "If a state-changing route was added: it is in scope, so raise the total and the\n"
        "in-scope count together. If it is genuinely server-to-server, exempt it by\n"
        "PIPELINE and say why — never by path.",
        file=sys.stderr,
    )
    raise SystemExit(1)

print(
    f"OK: {len(routes)} state-changing route(s) in {router_path}; "
    f"{len(partner)} partner_auth and {len(helpers)} test helpers exempt; "
    f"{len(in_scope)} in the counter's scope, which is what it declares."
)
PY
