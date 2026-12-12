#!/usr/bin/env bash
# Proves the effort and model table in core/src/ask.rs matches .agents/skills/gates/budget.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

python3 - .agents/skills/gates/budget core/src/ask.rs <<'PY' || fail "ask.rs and gates/budget disagree on the effort or model table"
import json, os, re, subprocess, sys

budget, ask = sys.argv[1], open(sys.argv[2]).read()
env = {k: v for k, v in os.environ.items() if not k.startswith("REINS_MODEL_")}

def query(dial, role, tool, failures):
    out = subprocess.check_output([budget, "--dial", dial, "--role", role, "--tool", tool, "--failures", str(failures), "--format", "json"], text=True, env=env)
    return json.loads(out)

block = re.search(r"EFFORT_MATRIX: &\[\(&str, \[&str; 4\]\)\] = &\[(.*?)\];", ask, re.S)
roles = re.search(r"SEAT_ROLES: \[&str; 4\] = \[(.*?)\]", ask, re.S)
if not block or not roles:
    sys.exit("cannot find EFFORT_MATRIX or SEAT_ROLES in ask.rs")
seat_roles = re.findall(r'"(\w+)"', roles.group(1))
rows = re.findall(r'\("(\w+)", \[(.*?)\]\)', block.group(1))
if len(rows) != 3:
    sys.exit(f"ask.rs has {len(rows)} dial rows, expected 3")
for dial, cells in rows:
    for role, effort in zip(seat_roles, re.findall(r'"(\w+)"', cells)):
        got = query(dial, role, "claude", 0)["effort"]
        if got != effort:
            sys.exit(f"{dial}/{role}: ask.rs says {effort}, budget says {got}")

names = dict(re.findall(r'model_name\("(REINS_MODEL_\w+)", "([^"]+)"\)', ask))
for tool, key in (("claude", "CLAUDE"), ("agy", "AGY")):
    for tier, word in (("standard", "STANDARD"), ("top", "TOP")):
        want = names.get(f"REINS_MODEL_{word}_{key}")
        got = query("medium", "builder", tool, 0 if tier == "standard" else 2)["model"]
        if want != got:
            sys.exit(f"{tool} {tier} model: ask.rs says {want!r}, budget says {got!r}")
PY
exit 0
