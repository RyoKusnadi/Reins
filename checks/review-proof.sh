cd "$(dirname "$0")/.." || exit 1
. checks/helpers/review-demo.sh
[ -x "$skill/check-review" ] || fail "missing $skill/check-review"
[ -x "$skill/sandbox" ] || fail "missing $skill/sandbox"

d=$tmp/demo
make_demo "$d"
echo "TOKEN=planted-env-$$" > "$d/.env"
sed -i '' 's/a + b$/a - b/' "$d/calc.py"
commit_change "$d"
outside=$tmp/outside
mkdir "$outside"

# report <proof>: one blocking finding with that proof.
report() { printf '# Review\n\n### add subtracts\nSeverity: blocking\nProof: `%s`\nWhy: demo.\n' "$1" > "$tmp/report.md"; }
verdict() { "$skill/check-review" "$tmp/report.md" "$d" main HEAD > "$tmp/verdict.txt" 2>&1; echo $?; }

report 'python3 -c "from calc import add; assert add(2, 2) == 4"'
[ "$(verdict)" = 1 ] || fail "a real bug (proof fails on the change, passes before) didn't block: $(tail -n 1 "$tmp/verdict.txt")"

report 'false'
[ "$(verdict)" = 0 ] || fail "a proof of false blocked: it fails on the code before the change too"

report 'python3 -c "from calc import add; assert add(2, 2) == 0"'
[ "$(verdict)" = 0 ] || fail "a proof that passes on the change blocked"

report "echo leak > $outside/written.txt"
[ "$(verdict)" = 0 ] || fail "a proof that writes outside its copy blocked"
[ -e "$outside/written.txt" ] && fail "a proof wrote outside its throwaway copy"

printf '# Review\n\n### add subtracts\nSeverity: blocking\nWhy: no proof given.\n' > "$tmp/report.md"
[ "$(verdict)" = 0 ] || fail "a blocking finding with no proof blocked"

printf '# Review\n\nNothing found.\n' > "$tmp/report.md"
[ "$(verdict)" = 0 ] || fail "a report with no findings blocked"

work=$tmp/work
mkdir "$work"
out=$("$skill/sandbox" proof "$work" "cat $HOME/.ssh/id_test" 2>&1)
echo "$out" | grep -q planted-secret && fail "a proof read ~/.ssh"
out=$("$skill/sandbox" proof "$work" "cat $d/.env" 2>&1)
echo "$out" | grep -q planted-env && fail "a proof read a .env file"
out=$("$skill/sandbox" proof "$work" "cat $d/.ENV" 2>&1)
echo "$out" | grep -q planted-env && fail "a proof read a .env file as .ENV"
out=$("$skill/sandbox" proof "$work" "cat $HOME/.SSH/id_test" 2>&1)
echo "$out" | grep -q planted-secret && fail "a proof read ~/.ssh as ~/.SSH"
out=$("$skill/sandbox" proof "$work" "python3 -c 'import socket; socket.create_connection((\"127.0.0.1\", 9))'" 2>&1)
echo "$out" | grep -q 'not permitted' || fail "a proof reached the network: $(echo "$out" | tail -n 1)"
"$skill/sandbox" proof "$work" 'echo inside > here.txt && mktemp -d > /dev/null' > /dev/null 2>&1 \
  || fail "a proof couldn't write inside its own copy"

start=$(date +%s)
out=$(REINS_PROOF_SECONDS=2 "$skill/sandbox" proof "$work" 'sleep 30' 2>&1)
status=$?
[ $(($(date +%s) - start)) -lt 15 ] || fail "a slow proof wasn't stopped at its time limit"
[ $status -ne 0 ] || fail "a proof stopped at its time limit counted as a pass"
echo "$out" | grep -q 'seconds' || fail "a stopped proof didn't say it ran out of time"
exit 0
