root=$(git rev-parse --show-toplevel) || exit 1
main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
rulebook=${1:-$root/AGENTS.md}
[ -f "$rulebook" ] && [ -r "$rulebook" ] || { echo "can't read the rulebook: $rulebook"; exit 1; }
rulebook=$(cd "$(dirname "$rulebook")" && pwd)/$(basename "$rulebook")
cd "$root" || exit 1

missing=()
while IFS= read -r path; do
  case "$path" in *"<"* | *" "*) continue ;; esac
  case "$path" in */* | *.md | *.sh | *.html | *.txt | *.log) ;; *) continue ;; esac
  [ -e "$path" ] && continue
  git check-ignore -q "$path" && [ -e "$main/$path" ] && continue
  missing+=("$path")
done < <(grep -o '`[^`]*`' "$rulebook" | tr -d '`' | sort -u)

[ ${#missing[@]} -eq 0 ] && exit 0
printf '%s\n' "${missing[@]}"
echo "AGENTS.md names paths that don't exist: ${missing[*]}"
exit 1
