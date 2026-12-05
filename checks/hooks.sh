status=0
while read -r config connector; do
  [ -z "$config" ] && continue
  if [ ! -f "$config" ]; then echo "missing hook settings: $config"; status=1
  elif ! grep -q "tripwires/connectors/$connector" "$config"; then echo "$config does not run tripwires/connectors/$connector"; status=1
  elif [ ! -f "tripwires/connectors/$connector" ]; then echo "missing tripwire plug: tripwires/connectors/$connector"; status=1
  fi
done <<'LIST'
.claude/settings.json claude_code.py
.agents/hooks.json antigravity.py
.codex/hooks.json codex.py
.cursor/hooks.json cursor.py
.github/hooks/reins.json copilot.py
.opencode/plugins/reins.js opencode.py
LIST
exit $status
