#!/usr/bin/env bash
# Fails when a .tf file has a non-ASCII byte outside a comment line.
# Some AWS services reject non-ASCII in description fields, sometimes only
# at apply time, so catch it before then.
#
# Usage: scripts/check-ascii.sh [repo_root]
# repo_root defaults to the parent of this script's directory.

set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  sed -n '2,7p' "$0"
  exit 0
fi

script_dir="$(dirname "${BASH_SOURCE[0]}")"
repo_root="${1:-${script_dir}/..}"

hit_count=0

while IFS= read -r -d '' tf_file; do
  # A line is a hit when it has a byte that is neither printable ASCII nor a
  # tab, and its first non-space character is not '#'.
  if file_hits="$(LC_ALL=C awk '
    /[^\t -~]/ {
      stripped = $0
      sub(/^[ \t]+/, "", stripped)
      if (substr(stripped, 1, 1) != "#") {
        print FILENAME ":" FNR ": " $0
      }
    }' "$tf_file")" && [[ -n "$file_hits" ]]; then
    printf '%s\n' "$file_hits"
    hit_count=$((hit_count + $(printf '%s\n' "$file_hits" | wc -l)))
  fi
done < <(find "$repo_root" -type d -name .terraform -prune -o -type f -name '*.tf' -print0)

if ((hit_count > 0)); then
  echo "check-ascii: ${hit_count} line(s) with non-ASCII characters" >&2
  exit 1
fi

echo "check-ascii: OK"
