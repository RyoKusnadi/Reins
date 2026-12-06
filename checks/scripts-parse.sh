status=0
for script in checks/run checks/*.sh; do
  bash -n "$script" 2>&1 || { echo "shell script does not parse: $script"; status=1; }
done
for script in $(find tripwires -name '*.py'); do
  python3 -c "import ast, sys; ast.parse(open(sys.argv[1]).read())" "$script" 2>&1 || { echo "python script does not parse: $script"; status=1; }
done
for config in $(find .claude .agents .codex .cursor .github/hooks -maxdepth 2 -name '*.json' 2>/dev/null); do
  python3 -m json.tool "$config" > /dev/null 2>&1 || { echo "config is not valid JSON: $config"; status=1; }
done
if command -v node > /dev/null 2>&1 && [ -f .opencode/plugins/reins.js ]; then
  node --check .opencode/plugins/reins.js 2>&1 || { echo "JS plugin does not parse: .opencode/plugins/reins.js"; status=1; }
fi
exit $status
