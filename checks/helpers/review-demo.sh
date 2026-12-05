# Sourced by the review checks, from the workshop root.
# A tiny demo project, stand-in reviewers, and a fake home with a planted secret.
skill=$PWD/.agents/skills/reviewer
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
fakebin=$tmp/bin
mkdir -p "$fakebin" "$tmp/home/.ssh"
echo "planted-secret-$$" > "$tmp/home/.ssh/id_test"
export HOME=$tmp/home
export FAKE_LOG=$tmp/calls.log
export PATH="$fakebin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset REINS_BASE FAKE_REPORT FAKE_ACTION

git_q() { git -c user.email=demo@example.com -c user.name=demo "$@"; }

plan_with_risk() { printf '# Plan: demo\n\n## Ask\n\nDemo.\n\n## Risk\n\n%s. Demo.\n' "$1"; }

# make_demo <dir>: a project on branch job/demo, with main as the code before the change.
make_demo() {
  local d=$1
  mkdir -p "$d/checks" "$d/plans/demo" "$d/web" "$d/auth" "$d/dist" "$d/tripwires"
  printf 'def add(a, b):\n    return a + b\n' > "$d/calc.py"
  printf '// app\nfunction total(a, b) {\n  return a + b;\n}\n' > "$d/web/app.js"
  printf '// login\nfunction ok(user) {\n  return user.active;\n}\n' > "$d/auth/login.js"
  printf 'function t(a,b){return a+b}\n' > "$d/dist/app.min.js"
  printf '{"lockfileVersion": 3}\n' > "$d/package-lock.json"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$d/tripwires/guard.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$d/checks/run"
  chmod +x "$d/checks/run"
  printf 'plans/\nreviews/\nmemory/\n' > "$d/.gitignore"
  git -C "$d" init -q -b main
  git_q -C "$d" add -A
  git_q -C "$d" commit -qm base
  git -C "$d" checkout -qb job/demo
  plan_with_risk Low > "$d/plans/demo/plan.md"
}

commit_change() { git_q -C "$1" add -A && git_q -C "$1" commit -qm change; }

# Stand-in agy and claude: log "<tool> <angle>", run $FAKE_ACTION, print $FAKE_REPORT.
fake_reviewers() {
  local tool
  for tool in agy claude; do
    cat > "$fakebin/$tool" <<EOF
#!/usr/bin/env bash
prompt="\${*: -1}"
angle=\$(printf '%s\n' "\$prompt" | sed -n 's/^Angle: //p' | head -n 1)
echo "$tool \$angle" >> "\$FAKE_LOG"
[ -n "\$FAKE_ACTION" ] && eval "\$FAKE_ACTION"
if [ -n "\$FAKE_REPORT" ]; then cat "\$FAKE_REPORT"; else echo "No findings."; fi
exit 0
EOF
    chmod +x "$fakebin/$tool"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/gitleaks"
  chmod +x "$fakebin/gitleaks"
}

calls() { cat "$FAKE_LOG" 2> /dev/null | grep -c .; }

fail() { echo "$1"; exit 1; }
