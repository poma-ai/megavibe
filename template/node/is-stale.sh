#!/bin/bash
# Exit successfully when an installed node file needs refreshing.
set -euo pipefail

node_dir="$1"
template_dir="${BASH_SOURCE[0]%/*}"
[[ -f "$node_dir/node.sh" ]] || exit 1
for file in node.sh pa-start.sh CLAUDE.md; do
  [[ -f "$template_dir/$file" ]] || continue
  [[ -f "$node_dir/$file" ]] || exit 0
  result=0
  cmp -s "$template_dir/$file" "$node_dir/$file" || result=$?
  [[ "$result" = 1 ]] && exit 0
done
exit 1
