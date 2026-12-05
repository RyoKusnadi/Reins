cd "$(dirname "$0")/.." || exit 1
. checks/helpers/review-demo.sh
[ -x "$skill/review-size" ] || fail "missing $skill/review-size"
n=0

# size <plan risk> <change command> <expected first word>: runs review-size on a fresh demo.
size() {
  n=$((n + 1))
  local d=$tmp/size$n
  make_demo "$d"
  plan_with_risk "$1" > "$d/plans/demo/plan.md"
  (cd "$d" && eval "$2")
  commit_change "$d"
  git -C "$d" diff main HEAD > "$d.diff"
  local got
  got=$("$skill/review-size" "$d/plans/demo/plan.md" "$d.diff" | head -n 1 | cut -d: -f1)
  [ "$got" = "$3" ] || fail "review-size said '$got', expected '$3', for: $2 (plan risk $1)"
}

reindent_js="sed -i '' 's/^  return a + b;/    return a + b;/' web/app.js"
size Low "$reindent_js" skip
size Low "printf '\n\n' >> web/app.js" skip
size Low "sed -i '' 's|^// app|// the app|' web/app.js" skip
size Low "echo 'function u(){}' >> dist/app.min.js" skip
size Low "sed -i '' 's/^    return a + b/        return a + b/' calc.py" Low
size Low "sed -i '' 's/a + b;/a - b;/' web/app.js" Low
size Low "sed -i '' 's/a + b;/a - b;/' web/app.js && sed -i '' 's/a + b/a - b/' calc.py" Medium
size Medium "sed -i '' 's/a + b;/a - b;/' web/app.js" Medium
size High "$reindent_js" High
size Low "sed -i '' 's/3/2/' package-lock.json" High
size Low "sed -i '' 's|^// login|// log in|' auth/login.js" High
size Low "echo '# note' >> tripwires/guard.sh" High
size Low "echo '# note' >> checks/run" High
size Low "mkdir -p deps && echo 'flask' > deps/requirements-dev.txt" High
size Probably "sed -i '' 's/a + b;/a - b;/' web/app.js" High
size Low "echo '/* ok */ return 0;' >> web/app.js" Low
size Low "echo '*total = 0;' >> web/app.js" Low
size Low "sed -i '' '3d' web/app.js && echo '  return a + b;' >> web/app.js" Low
size Low "sed -i '' 's/a + b;/a  +  b;/' web/app.js" Low
size Low "echo x >> web/app.js && printf 'exit 1\n' > tripwires/güard.sh" High
size Low "printf '// app\nfunction total(a, b) {\n/*\n  return a + b;\n*/\n}\n' > web/app.js" Low
size Low "printf '// app\n/*\n * adds\n */\nfunction total(a, b) {\n  return a + b;\n}\n' > web/app.js" skip
size Low "touch web/empty.js" Low
size Low "mkdir -p .agents && echo {} > .agents/hooks.json" High

# Every file the tripwires protect is High here too, so the two lists can't drift apart.
plan_with_risk Low > "$tmp/low.md"
protected=$(python3 -c 'import ast, re, sys; print("\n".join(ast.literal_eval(re.search(r"^PROTECTED = (\(.*?\))", open(sys.argv[1]).read(), re.S | re.M).group(1))))' tripwires/guard.py) \
  || fail "can't read PROTECTED from tripwires/guard.py"
for path in $protected; do
  case $path in *.json) ;; *) path=$path/x ;; esac
  printf 'diff --git a/%s b/%s\n@@ -1 +1 @@\n-a\n+b\n' "$path" "$path" > "$tmp/protected.diff"
  "$skill/review-size" "$tmp/low.md" "$tmp/protected.diff" | grep -q '^High:' || fail "$path is protected by the tripwires but isn't High in review-size"
done

out=$("$skill/review-size" "$tmp/missing-plan.md" "$tmp/size1.diff" 2>&1)
[ $? -eq 2 ] || fail "review-size didn't stop on a missing plan: $out"

# review itself: a skipped change calls no AI; each risk level calls its angles.
fake_reviewers
d=$tmp/run-skip
make_demo "$d"
(cd "$d" && eval "$reindent_js")
commit_change "$d"
out=$(cd "$d" && "$skill/review" plans/demo/plan.md 2>&1) || fail "review failed on a formatting-only change: $(echo "$out" | tail -n 1)"
[ "$(calls)" = 0 ] || fail "review called the AI $(calls) time(s) on a formatting-only change"

angles_for() {
  : > "$FAKE_LOG"
  local d=$tmp/run-$1
  make_demo "$d"
  plan_with_risk "$1" > "$d/plans/demo/plan.md"
  sed -i '' 's/a + b;/a - b;/' "$d/web/app.js"
  commit_change "$d"
  out=$(cd "$d" && "$skill/review" plans/demo/plan.md 2>&1) || fail "review failed at risk $1: $(echo "$out" | tail -n 1)"
  cut -d' ' -f2 "$FAKE_LOG" | sort | tr '\n' ' '
}
[ "$(angles_for Low)" = "safety " ] || fail "Low risk should call safety only, called: $(angles_for Low)"
[ "$(angles_for Medium)" = "overbuilding safety " ] || fail "Medium risk should call safety and overbuilding, called: $(angles_for Medium)"
[ "$(angles_for High)" = "overbuilding safety speed " ] || fail "High risk should call safety, speed and overbuilding, called: $(angles_for High)"
exit 0
