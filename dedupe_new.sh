#!/usr/bin/env bash
# Delete files in New/ that are exact duplicates of files in Movies/ or TV/
# on this drive. Dry run by default; pass --execute to actually delete.
# Copy this script to the root of each drive (next to rename_episodes.py).
#
# Usage: ./dedupe_new.sh            # dry run: list what would be deleted
#        ./dedupe_new.sh --execute  # delete them

execute=0
[[ "${1:-}" == "--execute" ]] && execute=1

cd "$(dirname "$0")"

if [[ ! -d New ]]; then
    echo "No New/ folder in $PWD; nothing to do."
    exit 0
fi

dirs=(New)
[[ -d Movies ]] && dirs+=(Movies)
[[ -d TV ]] && dirs+=(TV)
if (( ${#dirs[@]} == 1 )); then
    echo "No Movies/ or TV/ folder in $PWD; nothing to compare against."
    exit 0
fi

echo "Scanning ${dirs[*]} in $PWD for duplicates (this can take a while)..."

# For each duplicate set (blank-line separated), print New/ paths only if
# at least one copy lives outside New/.
mapfile -t to_delete < <(fdupes -r "${dirs[@]}" | awk 'BEGIN{RS=""; FS="\n"}
    { keep=0
      for (i=1;i<=NF;i++) if ($i !~ /^New\//) keep=1
      if (keep) for (i=1;i<=NF;i++) if ($i ~ /^New\//) print $i }')

if (( ${#to_delete[@]} == 0 )); then
    echo "No files in New/ duplicate anything in Movies/ or TV/. Nothing to do."
    exit 0
fi

echo
if (( execute )); then
    echo "=== Deleting these ${#to_delete[@]} file(s) in $PWD/New ==="
else
    echo "=== DRY RUN: these ${#to_delete[@]} file(s) in $PWD/New would be deleted ==="
fi
total=0
for f in "${to_delete[@]}"; do
    size=$(stat -c %s -- "$f")
    total=$((total + size))
    printf '  %8s  %s\n' "$(numfmt --to=iec "$size")" "$f"
done
echo "Total: $(numfmt --to=iec "$total")"

if (( ! execute )); then
    echo
    echo "Dry run only. Run with --execute to delete."
    exit 0
fi

for f in "${to_delete[@]}"; do
    rm -v -- "$f"
done
echo "Done. Deleted ${#to_delete[@]} file(s)."
