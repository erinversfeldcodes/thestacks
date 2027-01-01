"""Blank out the parts of a shell script that are DATA, keeping line numbers.

Emitted line-for-line, so `grep -n` over the result reports the ORIGINAL line
numbers. Three things are data and get blanked:

  * comments          — a `#` outside quotes, to end of line
  * heredoc bodies    — between `<<MARKER` / `<<-'MARKER'` and MARKER
  * literal string text — the inside of '...' and the literal runs of "..."

⛔ Blanking literal string text while keeping everything outside it is the whole
trick, and it is what separates a pipeline written as code from one written as
data. `cmd | grep -q "x"` keeps its `|` and both command words, because those
sit outside the quotes, and still matches. A plant like
`assert_contains "$SRC" 'inert | grep -q x'` has the entire pipeline inside one
single-quoted string, so blanking leaves `assert_contains "" ''` and it matches
nothing. No exemption list can make that distinction; it is a property of the
line, which is why this file replaces one.

⛔ A DOUBLE-QUOTED STRING IS NOT DATA, and getting this wrong is how the first
version of this file broke seven passing assertions in one run. `"..."`
undergoes expansion, so a command substitution inside it is executable code:

    X="prefix$(cat /etc/hosts | head -1)"

is a real hazard — under `set -e` that pipeline's 141 becomes the script's exit
status — and blanking the whole double-quoted run hid it. MEASURED: the gate's
own suite reported six assignment SHAPES accepted that it had previously
refused. So `$(…)` and backticks inside `"…"` are scanned as code, recursively,
and only the literal runs around them are blanked. Single quotes have no such
case: nothing expands inside `'…'`, which is why they can be blanked whole.

⚠️ `<<<` is a here-STRING and must NOT open a heredoc. The gate this serves is
written almost entirely in here-strings, so treating `<<<` as an opener would
swallow the rest of the file and report it clean.

⚠️ And the heredoc DELIMITER is consumed during the scan rather than matched
afterwards. `<<'STUB'` carries quotes that belong to the redirection token, not
to a string literal — blanking them first (the obvious order) loses the
delimiter, the body is never recognised as a body, and every hazard inside it
is read as code. Also measured, on the same first version.

⚖️ `--scan-exec-heredocs` is a third, independent knob, and it inverts the
default for ONE class of heredoc. A heredoc body is data for most callers
because it is content written somewhere else — but a body piped to an
interpreter (`python3 - <<'PY'`, `bash <<'SH'`) is a PROGRAM that runs here, so
it is guard logic, not data. With this flag on, such an EXECUTABLE body is not
blanked wholesale; instead each of its lines is passed through the same
comment-and-string blanking that real code gets (plus Python triple-quoted
strings, which span lines), so a planted success-exit inside it is visible while
its docstrings and error-message prose are not. A pure DATA heredoc
(`cat > file <<'EOF'`, a fixture written by a shell function) is still blanked
whole. The distinction is the consuming command, read off the opener line:
`_opener_is_executable`. Default stays OFF, so every other caller is unchanged —
only the guard-unbypassable gate, which must see a bypass planted in a gate's
`<<'PY'` body, passes it.
"""

import re
import sys

# `<<` or `<<-`, then an optional quote, then the delimiter word. The negative
# lookahead is what keeps here-strings out.
HEREDOC_AT = re.compile(r"<<-?[ \t]*(?!<)(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

# Commands whose stdin is EXECUTED as a program rather than consumed as data.
# A heredoc fed to one of these is guard logic; a heredoc fed to `cat`, `tee`,
# or a shell function that writes a file is a fixture. Basename-matched.
_INTERPRETERS = frozenset(
    {
        "python",
        "python2",
        "python3",
        "pypy",
        "pypy3",
        "bash",
        "sh",
        "dash",
        "zsh",
        "ksh",
        "mksh",
        "node",
        "nodejs",
        "ruby",
        "perl",
    }
)

# Shell words that can lead a simple command without being the command itself.
_LEADING_NOISE = frozenset(
    {"!", "if", "then", "elif", "else", "while", "until", "do", "{", "(", "[["}
)

# Command separators: the heredoc attaches to the command in the LAST segment.
# `$(` is listed before a bare `(` so a command substitution is one split, and
# `||`/`&&` before the single `|`/`&`.
_SEPARATORS = re.compile(r"\$\(|&&|\|\||[|;&(`]")


def _opener_is_executable(prefix):
    """True when the heredoc opened on this line feeds an interpreter.

    `prefix` is the raw line text to the left of `<<`. The heredoc attaches to
    the nearest preceding simple command, so take the last separator-delimited
    segment, drop leading env assignments and shell keywords, and look at the
    command word. A path (`/usr/bin/python3`) is basename-matched; a command
    variable used with the stdin marker (`"$YAML_PY" -`) is accepted on the `-`.

    ⚖️ When the command is not on this line — a backslash continuation that put
    the `python3` on the line above the `<<`, or a wrapper like `timeout 5
    python3` — the opener reads as DATA and its body stays blanked. The safe
    direction:
    a missed scan can only fail to flag, never flag a fixture, and defaulting the
    unknown to executable would un-blank data heredocs written by shell
    functions. No guarded script relies on the gap (the one continuation opener,
    in check-csrf-scope.sh, carries its declared count in shell ABOVE the body,
    so no success exit can sit between them there).
    """
    segment = _SEPARATORS.split(prefix)[-1]
    tokens = segment.split()
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok in _LEADING_NOISE or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            idx += 1
            continue
        break
    if idx >= len(tokens):
        return False
    cmd = tokens[idx].strip("'\"")
    base = cmd.rsplit("/", 1)[-1]
    if base in _INTERPRETERS:
        return True
    # `<cmd> -` — stdin-as-program, even when the command is a variable.
    return idx + 1 < len(tokens) and tokens[idx + 1] == "-"


def blank_exec_line(line, triple):
    """Blank one line of an EXECUTABLE heredoc body, preserving line structure.

    Returns (blanked_text, triple) where `triple` carries an unterminated Python
    triple-quoted string (`'''`/`\"\"\"`) into the next line — the one string
    form that spans lines, and so the one `blank_line` (which resets per line)
    cannot see. Comments and single-line string literals are blanked exactly as
    real code has them blanked, so a planted `sys.exit(0)` survives while the
    prose of a docstring or a `print(...)` message does not.
    """
    out = []
    i = 0
    n = len(line)
    if triple:
        close = line.find(triple)
        if close == -1:
            return " " * n, triple
        out.append(" " * (close + 3))
        i = close + 3
        triple = ""
    while i < n:
        ch = line[i]
        if ch == "#":
            out.append(" " * (n - i))
            i = n
            break
        if line.startswith("'''", i) or line.startswith('"""', i):
            quote = line[i : i + 3]
            close = line.find(quote, i + 3)
            if close == -1:
                out.append(" " * (n - i))
                triple = quote
                i = n
                break
            out.append(" " * (close + 3 - i))
            i = close + 3
            continue
        if ch in "'\"":
            j = i + 1
            while j < n and line[j] != ch:
                j += 2 if line[j] == "\\" else 1
            end = j + 1 if j < n else n
            out.append(" " * (end - i))
            i = end
            continue
        out.append(ch)
        i += 1
    return "".join(out), triple


def blank_line(line, keep_comments=False, keep_strings=False):
    """Return (blanked_text, heredocs_opened_by_this_line).

    Each opened heredoc is a `(delimiter, is_executable)` pair: `is_executable`
    is True when the body will be run by an interpreter rather than consumed as
    data, which `main` acts on only under `--scan-exec-heredocs`.

    Walks the line with an explicit mode stack. "code" is the default; "subst"
    is code inside `$(…)` or backticks and differs only in what ends it; "dq"
    and "sq" are the two string literals, and only "sq" is blanked wholesale.

    ⚖️ `keep_comments` exists for callers whose pattern IS a comment. The
    stub-provenance gate is one: its markers are comment lines, so stripping
    comments would blank the very thing it looks for — while it still needs
    heredoc bodies gone, because a test suite that PLANTS a marker inside a
    heredoc would otherwise be counted as carrying one. Default stays off, so
    absence checks keep their comment-stripping and do not start reading the
    prose that explains the pattern they ban.

    ⚖️ `keep_strings` is the second independent knob, for callers whose pattern
    lives INSIDE a quoted string. The stub-provenance gate again: a stub is
    defined as `cat > "$STUBS/fly"`, so the path it needs is double-quoted, and
    blanking string literals made that gate find zero stubs in a tree with
    seven. Both flags default off, so the hazard scanner this file was written
    for is unaffected — it needs exactly the opposite of both.

    ⚠️ With both flags on, the only thing still blanked is heredoc BODIES, which
    is the irreducible part: a heredoc body is data for every caller, because it
    is content being written somewhere else rather than code being run here.
    """
    out = []
    openers = []
    # Each frame: (mode, paren_depth). paren_depth only matters for "subst".
    stack = [["code", 0]]
    i = 0
    n = len(line)

    while i < n:
        mode = stack[-1][0]
        ch = line[i]

        if mode in ("code", "subst"):
            # A command substitution opens a nested code context in every mode
            # that can contain one.
            if line.startswith("$(", i):
                out.append("$(")
                stack.append(["subst", 0])
                i += 2
                continue
            if ch == "`":
                out.append("`")
                stack.append(["btick", 0])
                i += 1
                continue
            if mode == "subst":
                if ch == "(":
                    stack[-1][1] += 1
                    out.append(ch)
                    i += 1
                    continue
                if ch == ")":
                    if stack[-1][1] == 0:
                        stack.pop()
                    else:
                        stack[-1][1] -= 1
                    out.append(ch)
                    i += 1
                    continue
            # Heredoc redirection, consumed whole so its quotes are never
            # mistaken for a string literal. The opener is classified from the
            # command to its left, so a caller can tell an executable body
            # (guard logic) from a data one (a fixture) without re-parsing.
            m = HEREDOC_AT.match(line, i)
            if m:
                openers.append((m.group(2), _opener_is_executable(line[: m.start()])))
                out.append(m.group(0))
                i = m.end()
                continue
            # A comment only ends the line at the OUTERMOST code level; inside
            # `$( … )` a `#` is still a comment, so treat it the same way and
            # stop — the rest of the line cannot be code either way.
            if ch == "#":
                if keep_comments:
                    out.append(line[i:])
                break
            if ch == "'":
                out.append(ch)
                stack.append(["sq", 0])
                i += 1
                continue
            if ch == '"':
                out.append(ch)
                stack.append(["dq", 0])
                i += 1
                continue
            out.append(ch)
            i += 1
            continue

        if mode == "btick":
            if ch == "`":
                stack.pop()
                out.append(ch)
                i += 1
                continue
            out.append(ch)
            i += 1
            continue

        if mode == "sq":
            # Nothing expands inside single quotes, so the whole run is data.
            if ch == "'":
                stack.pop()
                out.append(ch)
            else:
                out.append(ch if keep_strings else " ")
            i += 1
            continue

        # mode == "dq": literal runs are data, but substitutions are code.
        if ch == "\\" and i + 1 < n:
            out.append(line[i : i + 2] if keep_strings else "  ")
            i += 2
            continue
        if line.startswith("$(", i):
            out.append("$(")
            stack.append(["subst", 0])
            i += 2
            continue
        if ch == "`":
            out.append("`")
            stack.append(["btick", 0])
            i += 1
            continue
        if ch == '"':
            stack.pop()
            out.append(ch)
            i += 1
            continue
        out.append(ch if keep_strings else " ")
        i += 1

    return "".join(out), openers


def main():
    keep_comments = "--keep-comments" in sys.argv[1:]
    keep_strings = "--keep-strings" in sys.argv[1:]
    scan_exec = "--scan-exec-heredocs" in sys.argv[1:]
    pending = []  # stack of (delimiter, is_executable) for open heredocs
    triple = ""  # Python triple-quote carried across lines of an executable body
    for raw in sys.stdin.read().split("\n"):
        line = raw.rstrip("\n")
        if pending:
            delimiter, is_executable = pending[0]
            # Accepting the delimiter either bare or indented ends the body
            # sooner than bash would for a non-`<<-` heredoc, which can only
            # un-hide code, never hide it. The delimiter line itself is never
            # body content, and bash ends the body here regardless of any
            # quote state inside it — so the triple carry is discarded.
            if line.strip() == delimiter:
                pending.pop(0)
                triple = ""
                print("")
                continue
            if scan_exec and is_executable:
                # Guard logic, not data: blank it the way code is blanked.
                blanked, triple = blank_exec_line(line, triple)
                print(blanked)
            else:
                # A data heredoc body is content written elsewhere: all data.
                print("")
            continue
        text, openers = blank_line(line, keep_comments=keep_comments, keep_strings=keep_strings)
        pending.extend(openers)
        print(text)


main()
