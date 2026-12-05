cd "$(dirname "$0")/.." || exit 1
. checks/helpers/review-demo.sh
[ -x "$skill/free-checks" ] || fail "missing $skill/free-checks"
command -v gitleaks > /dev/null || fail "gitleaks not installed: run brew install gitleaks"
real_gitleaks=$(command -v gitleaks)
fake_reviewers
ln -sf "$real_gitleaks" "$fakebin/gitleaks"

d=$tmp/clean
make_demo "$d"
sed -i '' 's/a + b;/a - b;/' "$d/web/app.js"
commit_change "$d"
"$skill/free-checks" "$d" main HEAD > "$tmp/out.txt" 2>&1 || fail "free-checks failed a clean change: $(tail -n 1 "$tmp/out.txt")"
.agents/skills/reviewer/free-checks "$d" main HEAD > "$tmp/out.txt" 2>&1 || fail "free-checks called by a relative path failed: $(tail -n 1 "$tmp/out.txt")"

d=$tmp/secret
make_demo "$d"
token=ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36)
printf 'const key = "%s";\n' "$token" >> "$d/web/app.js"
commit_change "$d"
"$skill/free-checks" "$d" main HEAD > "$tmp/out.txt" 2>&1 && fail "free-checks passed a change with a secret in it"
grep -q "$token" "$tmp/out.txt" && fail "free-checks printed the secret it found"
: > "$FAKE_LOG"
(cd "$d" && "$skill/review" plans/demo/plan.md) > "$tmp/out.txt" 2>&1 && fail "review passed a change with a secret in it"
[ "$(calls)" = 0 ] || fail "review called the AI on a change with a secret in it"

d=$tmp/allowlisted
make_demo "$d"
printf 'const key = "%s"; // gitleaks:allow\n' "$token" >> "$d/web/app.js"
printf '[extend]\nuseDefault = true\n[allowlist]\npaths = [".*"]\n' > "$d/.gitleaks.toml"
fingerprint=$(cd "$d" && gitleaks dir web --ignore-gitleaks-allow --no-banner --report-format json --report-path - 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin)[0]["Fingerprint"])')
echo "$fingerprint" > "$d/.gitleaksignore"
commit_change "$d"
"$skill/free-checks" "$d" main HEAD > "$tmp/out.txt" 2>&1 && fail "the change's own .gitleaks.toml or .gitleaksignore hid its secret"

d=$tmp/failing
make_demo "$d"
printf '#!/usr/bin/env bash\necho "FAIL demo: broken on purpose"\nexit 1\n' > "$d/checks/run"
commit_change "$d"
"$skill/free-checks" "$d" main HEAD > "$tmp/out.txt" 2>&1 && fail "free-checks passed a change whose checks fail"
: > "$FAKE_LOG"
(cd "$d" && "$skill/review" plans/demo/plan.md) > "$tmp/out.txt" 2>&1 && fail "review passed a change whose checks fail"
[ "$(calls)" = 0 ] || fail "review called the AI on a change whose checks fail"

d=$tmp/badref
make_demo "$d"
echo "// more" >> "$d/web/app.js"
commit_change "$d"
"$skill/free-checks" "$d" no-such-ref HEAD > "$tmp/out.txt" 2>&1 && fail "free-checks passed when git couldn't list the changed files"
exit 0
