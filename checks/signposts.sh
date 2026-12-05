status=0
while read -r file; do
  [ -z "$file" ] && continue
  if [ ! -f "$file" ]; then echo "missing signpost: $file"; status=1
  elif ! grep -q "AGENTS.md" "$file"; then echo "signpost does not point to AGENTS.md: $file"; status=1
  fi
done < checks/signposts.txt
exit $status
