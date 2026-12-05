status=0
for folder in plans research reviews checks tripwires memory .agents/skills; do
  [ -d "$folder" ] || { echo "missing folder: $folder"; status=1; }
done
exit $status
