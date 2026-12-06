#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

sweep=.agents/skills/gates/comment-sweep
free=.agents/skills/reviewer/free-checks
[ -x "$sweep" ] || fail "missing $sweep"
[ -x "$free" ] || fail "missing $free"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

# Test 1: Python file with keep-list comments + disallowed comments + lint suppressions + URLs.
cat > "$tmp/sample.py" <<'EOF'
#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Quirk: macOS mktemp ignores TMPDIR without a template (https://example.com/mktemp)
# Why: hard-link is atomic (memory/decisions.md#atomic-claim)
# TODO(#42) tighten timeout

def calculate_total(items):
    """Return the sum of item prices."""
    # workaround: skip negative prices
    # do not remove
    url = "https://example.com/a#frag"
    x = len(items)  # noqa: E501
    y = x + 1  # type: ignore
    return y if url else 0
EOF

out=$("$sweep" --check "$tmp/sample.py" 2>&1) && fail "comment-sweep passed disallowed python comments"
printf '%s\n' "$out" | grep -q 'calculate_total' || fail "comment-sweep did not flag enclosing function to reshape: $out"

"$sweep" --apply "$tmp/sample.py" >/dev/null 2>&1 || fail "comment-sweep --apply failed"
"$sweep" --check "$tmp/sample.py" >/dev/null 2>&1 || fail "comment-sweep --check still failed after --apply"

grep -q '#!/usr/bin/env python3' "$tmp/sample.py" || fail "shebang was removed"
grep -q 'SPDX-License-Identifier: MIT' "$tmp/sample.py" || fail "license header was removed"
grep -q 'Quirk: macOS mktemp' "$tmp/sample.py" || fail "cited quirk comment was removed"
grep -q 'memory/decisions.md#atomic-claim' "$tmp/sample.py" || fail "decisions.md Why comment was removed"
grep -q 'TODO(#42)' "$tmp/sample.py" || fail "issue link comment was removed"
grep -q 'Return the sum of item prices.' "$tmp/sample.py" || fail "public docstring was removed"
grep -q 'https://example.com/a#frag' "$tmp/sample.py" || fail "URL inside string literal was corrupted"
grep -q 'x = len(items)' "$tmp/sample.py" || fail "same-line code was deleted when stripping inline # noqa"
grep -qE 'workaround|do not remove|noqa|type: ignore' "$tmp/sample.py" && fail "disallowed comments survived --apply"

# Test 2: JS regex literals, block comment splicing, workaround JSDoc rejection, Rust lifetimes/inline allow, CSS url().
cat > "$tmp/app.js" <<'EOF'
/** Public API: adds two numbers. */
function add(a, b) {
  // workaround: coerce
  // eslint-disable-next-line
  // @ts-ignore
  const clean = String(a).replace(/'/g, "\\'");
  const u = "https://example.com//path";
  return clean ? a + b : 0; // add them
}
/** workaround: sneaky doc */
function badDoc() {
  foo(); /* old
   hack */ bar();
}
EOF
"$sweep" --check "$tmp/app.js" >/dev/null 2>&1 && fail "comment-sweep passed disallowed JS comments"
"$sweep" --apply "$tmp/app.js" >/dev/null 2>&1 || fail "comment-sweep --apply failed on JS"
"$sweep" --check "$tmp/app.js" >/dev/null 2>&1 || fail "JS failed check after --apply"
grep -q 'Public API: adds two numbers' "$tmp/app.js" || fail "JSDoc was removed"
grep -q 'https://example.com//path' "$tmp/app.js" || fail "JS URL literal was corrupted after regex"
grep -q 'foo(); bar();' "$tmp/app.js" || fail "multi-line /* */ splice broke surrounding code: $(cat "$tmp/app.js")"
grep -qE 'eslint-disable|@ts-ignore|workaround|add them' "$tmp/app.js" && fail "JS disallowed comments survived"

cat > "$tmp/site.css" <<'EOF'
.hero { background: url(//cdn.example.com/x.png); }
EOF
"$sweep" --check "$tmp/site.css" >/dev/null 2>&1 || fail "CSS url(//...) was falsely flagged"

cat > "$tmp/lib.rs" <<'EOF'
/// Public API doc
fn borrow<'a>(s: &'static str) -> &'a str { s }
#[allow(dead_code)] fn helper() -> i32 {
    // plain note
    42
}
EOF
"$sweep" --check "$tmp/lib.rs" >/dev/null 2>&1 && fail "comment-sweep passed inline #[allow(...)] and plain comment in Rust"
"$sweep" --apply "$tmp/lib.rs" >/dev/null 2>&1 || fail "comment-sweep --apply failed on Rust"
"$sweep" --check "$tmp/lib.rs" >/dev/null 2>&1 || fail "Rust failed check after --apply"
grep -q '/// Public API doc' "$tmp/lib.rs" || fail "Rust doc comment removed"
grep -q 'fn helper()' "$tmp/lib.rs" || fail "Rust fn helper deleted when stripping inline #[allow]"
grep -qE 'allow\(dead_code\)|plain note' "$tmp/lib.rs" && fail "Rust lint suppression or plain comment survived"

# Test 3: Bash heredocs, embedded shebangs, multi-line strings, and shellcheck disable.
cat > "$tmp/run.sh" <<'EOF'
#!/usr/bin/env bash
# shellcheck disable=SC2086
cat <<'INNER' > /dev/null
#!/usr/bin/env bash
# inside heredoc stays untouched
INNER
msg="line 1
# inside multiline string stays untouched"
echo "$1" "$msg"
EOF
"$sweep" --check "$tmp/run.sh" >/dev/null 2>&1 && fail "comment-sweep passed shellcheck disable"
"$sweep" --apply "$tmp/run.sh" >/dev/null 2>&1 || fail "comment-sweep --apply failed on shell"
"$sweep" --check "$tmp/run.sh" >/dev/null 2>&1 || fail "shell failed check after --apply"
grep -q '#!/usr/bin/env bash' "$tmp/run.sh" || fail "bash shebang removed"
grep -q '# inside heredoc stays untouched' "$tmp/run.sh" || fail "heredoc content was corrupted"
grep -q '# inside multiline string stays untouched' "$tmp/run.sh" || fail "multiline string content was corrupted"
grep -q 'shellcheck disable' "$tmp/run.sh" && fail "shellcheck disable survived"

# Test 4: Integration with reviewer/free-checks on a diff.
. checks/helpers/review-demo.sh
d=$tmp/repo
make_demo "$d"
printf 'function sub(a, b) {\n  // workaround: temp\n  return a - b;\n}\n' >> "$d/web/app.js"
commit_change "$d"
"$free" "$d" main HEAD > "$tmp/free.out" 2>&1 && fail "free-checks passed a diff with a disallowed comment"
"$sweep" --apply "$d/web/app.js" >/dev/null 2>&1
git_q -C "$d" add -A && git_q -C "$d" commit -qm "swept"
"$free" "$d" main HEAD > "$tmp/free.out" 2>&1 || fail "free-checks failed after comment-sweep --apply: $(tail -n 1 "$tmp/free.out")"
exit 0
