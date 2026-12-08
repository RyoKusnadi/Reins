#!/usr/bin/env bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
tool="$root/.agents/skills/night-run/usage-gauge"
fail() { echo "FAIL: $1"; exit 1; }

[ -x "$tool" ] || fail "missing executable $tool"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
mkdir -p "$repo/.reins/runtime/j1" "$repo/.reins/runtime/j2/tries/1" "$repo/.reins/state"

cat > "$repo/.reins/runtime/j1/usage.jsonl" <<'JSONL'
{"job":"j1","helper":"builder","round":1,"tool":"claude","input_tokens":1000,"output_tokens":300,"cache_read_tokens":8500,"cache_creation_tokens":500,"total_tokens":2650,"memory_tokens":10000,"memory_pct":5.0,"reuse_pct":85.0,"recorded_at":"2026-12-08T00:10:00Z"}
{"job":"j1","helper":"builder","round":2,"tool":"claude","input_tokens":8000,"output_tokens":400,"cache_read_tokens":2000,"cache_creation_tokens":0,"total_tokens":8600,"memory_tokens":10000,"memory_pct":5.0,"reuse_pct":20.0,"recorded_at":"2026-12-08T00:15:00Z"}
JSONL

cat > "$repo/.reins/runtime/j2/tries/1/usage.jsonl" <<'JSONL'
{"job":"j2","helper":"builder","round":2,"tool":"agy","input_tokens":50000,"output_tokens":1000,"cache_read_tokens":45000,"cache_creation_tokens":5000,"total_tokens":60500,"memory_tokens":100000,"memory_pct":50.0,"reuse_pct":45.0,"recorded_at":"2026-12-08T00:20:00Z"}
JSONL

cat > "$repo/.reins/state/j3.json" <<'JSON'
{"job":"j3","status":"active","rounds":1,"restarts":0,"tokens":1200}
JSON

cat > "$tmp/q_ok.json" <<'JSON'
{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.55,"reset_time":"2026-12-13T16:32:24Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.64,"reset_time":"2026-12-08T05:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.50,"reset_time":"2026-12-12T09:31:11Z"},{"id":"3p-5h","window":"5h","remaining_fraction":0.80,"reset_time":"2026-12-08T05:00:00Z"}]}]}}}
JSON

out_ok=$("$tool" --repo "$repo" --quota-file "$tmp/q_ok.json" --check-headroom --strict --weekly-reserve 20 --five-hour-reserve 10 --json) || fail "healthy quota check failed"
python3 - "$out_ok" <<'PY' || fail "unexpected usage-gauge ok json"
import json, sys
d = json.loads(sys.argv[1])
assert d["headroom_ok"] is True, d
assert d["weekly_remaining_pct"] == 50.0, d
assert d["five_hour_remaining_pct"] == 64.0, d
assert d["reuse_drop_alarm"] is True, d
assert "j1" in d["by_job"] and "j2" in d["by_job"] and "j3" in d["by_job"], d
assert "builder" in d["by_helper"], d
assert d["by_tool"]["claude"]["total_tokens"] > 0 and d["by_tool"]["agy"]["total_tokens"] > 0, d
assert d["by_job"]["j2"]["memory_zone"] == "wrap-up", d
PY

cat > "$tmp/q_low_week.json" <<'JSON'
{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.70},{"window":"5h","remaining_fraction":0.80}]},{"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":0.18},{"window":"5h","remaining_fraction":0.90}]}]}}}
JSON
if "$tool" --repo "$repo" --quota-file "$tmp/q_low_week.json" --check-headroom --strict --weekly-reserve 20 --five-hour-reserve 10 --json > "$tmp/low_w.json" 2>/dev/null; then
  fail "low weekly quota was not blocked"
fi
python3 - "$tmp/low_w.json" <<'PY' || fail "low weekly stop_reason mismatch"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert d["headroom_ok"] is False and d["stop_reason"] == "weekly_reserve", d
assert d["weekly_remaining_pct"] == 18.0, d
PY

cat > "$tmp/q_low_5h.json" <<'JSON'
{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.60},{"window":"5h","remaining_fraction":0.08}]}]}}}
JSON
if "$tool" --repo "$repo" --quota-file "$tmp/q_low_5h.json" --check-headroom --strict --weekly-reserve 20 --five-hour-reserve 10 --json > "$tmp/low_5h.json" 2>/dev/null; then
  fail "low 5h quota was not blocked"
fi
python3 - "$tmp/low_5h.json" <<'PY' || fail "low 5h stop_reason mismatch"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert d["headroom_ok"] is False and d["stop_reason"] == "five_hour_reserve", d
PY

printf 'not-json\n' > "$tmp/q_bad.json"
if "$tool" --repo "$repo" --quota-file "$tmp/q_bad.json" --check-headroom --strict --json > "$tmp/bad.json" 2>/dev/null; then
  fail "corrupt quota did not fail closed in --strict mode"
fi
python3 - "$tmp/bad.json" <<'PY' || fail "bad quota stop_reason mismatch"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert d["headroom_ok"] is False and d["stop_reason"] == "quota_unreadable", d
PY

cat > "$tmp/q_str.json" <<'JSON'
{"groups":[{"name":"Gemini","buckets":[{"window":"weekly","remaining_fraction":"0.01"},{"window":"5h","remaining_fraction":0.9}]}]}
JSON
if "$tool" --repo "$repo" --quota-file "$tmp/q_str.json" --check-headroom --strict --json >/dev/null 2>&1; then
  fail "strict mode accepted string remaining_fraction"
fi

cat > "$tmp/q_split.json" <<'JSON'
{"groups":[{"name":"A","buckets":[{"window":"weekly","remaining_fraction":0.9}]},{"name":"B","buckets":[{"window":"5h","remaining_fraction":0.9}]}]}
JSON
if "$tool" --repo "$repo" --quota-file "$tmp/q_split.json" --check-headroom --strict --json >/dev/null 2>&1; then
  fail "strict mode accepted group missing weekly or 5h bucket"
fi

echo "usage-gauge ok"
exit 0
