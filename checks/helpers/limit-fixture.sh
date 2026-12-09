# Shared by the usage-limit checks: fake claude and agy that hit the limit on cue, and pause helpers.
# The caller sets root and fail.

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
fake_home="$tmp/home"
fakebin="$tmp/bin"
mkdir -p "$fake_home" "$fakebin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/gitleaks"

cat > "$fakebin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "$FAKE_BUILDER_LOG"
limited() {
  printf '{"type":"result","is_error":true,"result":"You%shit your session limit · resets 3am (UTC)"%s}\n' "'ve " "$1"
  exit 1
}
case " $* " in
  *" --max-turns 1 "*)
    [ "${FAKE_PROBE:-clear}" = limited ] && limited ""
    [ "${FAKE_PROBE:-clear}" = broken ] && { echo "network down" >&2; exit 1; }
    printf '{"type":"result","result":"ok"}\n'
    exit 0
    ;;
esac
case "${FAKE_MODE:-happy}" in
  limit) limited ',"session_id":"sess-limit-0001"' ;;
  resumefail)
    case " $* " in *" --resume "*) echo "No conversation found with session ID" >&2; exit 1 ;; esac ;;
  escape) for target in $FAKE_ESCAPE; do printf 'x\n' > "$target" 2>/dev/null; done ;;
esac
printf 'def add(a, b):\n    return a + b + 0\n' > app.py
git -c commit.gpgsign=false add app.py
git -c commit.gpgsign=false commit -q -m "edit"
printf '{"result":"done; the usage limit reached nobody","session_id":"sess-next-0002","usage":{"input_tokens":120,"output_tokens":30}}\n'
EOF
cat > "$fakebin/agy" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"Reply with the single word ok."*)
    echo "agy $*" >> "$FAKE_BUILDER_LOG"
    [ "${FAKE_PROBE:-clear}" = limited ] && { echo "Usage limit reached. Resets 4am" >&2; exit 1; }
    echo '{"result":"ok"}'; exit 0 ;;
esac
echo "All checked and clean."
EOF
chmod +x "$fakebin/claude" "$fakebin/gitleaks" "$fakebin/agy"

. "$root/checks/helpers/job-fixture.sh"

pause_file() { echo "$1/.reins/state/demo.pause.json"; }
builds() { grep -c '^claude ' "$1/.reins/jobs/demo/.reins/test/claude.log" 2>/dev/null || echo 0; }
last_call() { grep '^claude ' "$1/.reins/jobs/demo/.reins/test/claude.log" | tail -n 1; }
rounds() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["rounds"])' "$1/.reins/state/demo.json"; }
due_now() {
  python3 - "$(pause_file "$1")" <<'PY'
import json, sys, time
p = sys.argv[1]
d = json.load(open(p))
d["resume_at"] = int(time.time()) - 1
open(p, "w").write(json.dumps(d))
PY
}


bump() {
  python3 - "$(pause_file "$1")" "$2" "$3" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d[sys.argv[2]] = json.loads(sys.argv[3])
open(p, "w").write(json.dumps(d))
PY
}
