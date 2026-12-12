#!/usr/bin/env bash
# job-state touches-safety fails closed: anything but a clean readable plan with a plain areas section says "safety" (or exits non-zero).
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
js="$root/.agents/skills/gates/job-state"
tmp=$(mktemp -d) || exit 1
trap 'chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

plan() { # name areas-text (empty text = empty section; "NOHEAD" = no heading)
  mkdir -p "$tmp/plans/$1"
  if [ "$2" = "NOHEAD" ]; then
    printf '# Plan\n\n## Areas\n\ntripwires/x\n' >"$tmp/plans/$1/plan.md"
  else
    printf '# Plan\n\n## Areas it touches\n\n%s\n\n## Steps\n\nbuild\n' "$2" >"$tmp/plans/$1/plan.md"
  fi
}
answer() { REINS_MAIN="$tmp" python3 "$js" touches-safety "$1" 2>/dev/null; }
expect_safe() { # job why
  local out code
  out=$(answer "$1"); code=$?
  if [ $code -eq 0 ] && [ "$out" != "safety" ]; then fail "$2: got '$out' (exit $code), wanted safety or a non-zero exit"; fi
}
expect_plain() {
  local out
  out=$(answer "$1")
  [ "$out" = "plain" ] || fail "$2: wanted plain, got '$out'"
}

plan plain "the app screens and the board routes"
expect_plain plain "a plain plan"

# Fail-closed cases.
expect_safe nosuch "missing plan"
plan nohead NOHEAD;                  expect_safe nohead "missing areas heading"
plan unread "the screens";           chmod 000 "$tmp/plans/unread/plan.md"; expect_safe unread "unreadable plan"
mkdir -p "$tmp/plans/link"; plan realone "the screens"
ln -s "$tmp/plans/realone/plan.md" "$tmp/plans/link/plan.md";  expect_safe link "symlinked plan"
mkdir -p "$tmp/plans/dangling"; ln -s "$tmp/none" "$tmp/plans/dangling/plan.md"; expect_safe dangling "dangling plan symlink"

# Word markers, with and without a slash.
i=0
for words in "the tripwires folder" "the tripwire scripts" "the hooks" "a hook script" "tripwires/x" "hooks/y" ".claude" "the .claude folder" "settings.json" "hooks.json" "Tripwires"; do
  i=$((i + 1)); plan "w$i" "$words"; expect_safe "w$i" "marker '$words'"
done

# The whole plan is scanned, not just one areas section.
rawplan() { mkdir -p "$tmp/plans/$1"; printf '%b' "$2" >"$tmp/plans/$1/plan.md"; }
rawplan second '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nbuild\n\n## Areas it touches\n\ntripwires/x\n'
expect_safe second "a second areas section"
rawplan quoted '# Plan\n\nThe heading "## Areas it touches" lists the files.\n\n## Areas it touches\n\ntripwires/x\n'
expect_safe quoted "the heading phrase quoted in prose before the real heading"
rawplan bodyonly '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nEdit the hooks first.\n'
expect_safe bodyonly "a marker only in the body"
rawplan agentsenv '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nSet REINS_HANDS_ON before the run.\n'
expect_safe agentsenv "REINS_HANDS_ON in the body"
body() { rawplan "$1" "# Plan\\n\\n## Areas it touches\\n\\napp\\n\\n## Steps\\n\\n$2\\n"; }
body okbase 'build the screens'; expect_plain okbase "a plain plan with a body"
body nonascii $'build the tr\xe2\x80\x8bipwires'; expect_safe nonascii "a zero-width space"
body cyrillic $'edit tr\xd1\x96pwires'; expect_safe cyrillic "a Cyrillic look-alike"
body typo $'edit the screens \xe2\x80\x94 \xe2\x80\x9cquickly\xe2\x80\x9d \xe2\x80\x93 now\xe2\x80\xa6 \xc2\xb7 2\xc3\x97 \xe2\x86\x92 done'; expect_plain typo "em dashes, curly quotes and symbols only"
body fwletters $'edit the \xef\xbd\x94ripwires'; expect_safe fwletters "fullwidth letters fold to a safety word"
body fwplain $'edit the \xef\xbd\x93creens'; expect_plain fwplain "a fullwidth letter folds to plain ASCII"
body zerow $'edit the screens\xe2\x80\x8b'; expect_safe zerow "a trailing zero-width space"
body accent $'edit the caf\xc3\xa9'; expect_safe accent "a non-ASCII letter"
body combining $'edit the scre\xcc\x81ens'; expect_safe combining "a combining mark"
for m in 'CLAUDE.md' '.gitconfig' 'the git config' '.git/config'; do
  k="mk2$(printf '%s' "$m" | tr -c 'a-zA-Z' '_')"; body "$k" "edit $m"; expect_safe "$k" "marker $m"
done
rawplan fenced '# Plan\n\n## Areas it touches\n\n```\n# note\n```\nsrc/\n\n## Steps\n\nbuild\n'
expect_plain fenced "a fenced # line inside the areas section"
rawplan fencedonly '# Plan\n\n## Areas it touches\n\n## Steps\n\n```\n# note\n```\n'
expect_safe fencedonly "a fence in the next section does not fill an empty areas section"
body entnum '&#116;ripwires'; expect_safe entnum "a numeric entity"
body entname 'the screens &amp; more'; expect_safe entname "a named entity"
body dash 'edit the trip-wires'; expect_safe dash "trip-wires"
body under 'edit the trip_wires'; expect_safe under "trip_wires"
body brk 'edit the trip\nwires'; expect_safe brk "a line break inside tripwires"
rawplan nohead2 '# Plan\n\n## Areas\n\napp\n\n## Steps\n\nbuild\n'; expect_safe nohead2 "no areas heading and no safety word"
rawplan empty2 '# Plan\n\n## Areas it touches\n\n## Steps\n\nbuild\n'; expect_safe empty2 "an empty areas section and no safety word"
for m in '.agents/skills/gates/job-state' 'AGENTS.md' '.reins/locks' '.reins/state/x.json' 'guard.py' 'locks.py' '.mcp.json'; do
  body "mk$(printf '%s' "$m" | tr -c 'a-z' '_')" "edit $m"; expect_safe "mk$(printf '%s' "$m" | tr -c 'a-z' '_')" "marker $m"
done
# checks/ is not tripwire-protected, so it is not a safety area.
plan chk $'`src/`\n`checks/foo.sh`'; expect_plain chk "areas src/ and checks/foo.sh"
plan nosecrets "the app never reads secrets"; expect_plain nosecrets "the word secrets in a sentence"
for m in 'secrets/x' 'secrets.json' '.secrets'; do
  k="sec$(printf '%s' "$m" | tr -c 'a-z' '_')"; body "$k" "edit $m"; expect_safe "$k" "file-like $m"
done
body chkdone 'run checks/ok.sh when done'; expect_plain chkdone "a plan that only runs a check"
rawplan emptyfile ''
expect_safe emptyfile "an empty plan"

echo "job-state-safety ok"
