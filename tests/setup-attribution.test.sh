#!/bin/bash
# setup.sh's user-settings merge: statusLine as before, attribution only where the user has none.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v jq >/dev/null || { echo "skip: jq missing"; exit 0; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/setup-attr.XXXXXX")
eval "$(sed -n '/^MEGAVIBE_SETTINGS=/p' "$REPO/setup.sh")"
eval "$(sed -n '/MV_SETTINGS_MERGE_BEGIN/,/MV_SETTINGS_MERGE_END/p' "$REPO/setup.sh" | grep -v '^# MV_')"
pass=0; fail=0
merge() { printf '%s' "$1" | jq -c --argjson mv "$MEGAVIBE_SETTINGS" "$MEGAVIBE_MERGE"; }
check() { # name input jq-test
  local out; out=$(merge "$2")
  if printf '%s' "$out" | jq -e "$3" >/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: $out"; fi
}
C='Co-authored-by: megavibe <megavibe@poma-ai.com>'
check empty '{}' ".attribution.commit==\"$C\" and .attribution.pr==\"\" and .statusLine.padding==2"
check user-commit '{"attribution":{"commit":"mine"}}' '.attribution.commit=="mine" and .attribution.pr==""'
check user-pr '{"attribution":{"pr":"mypr"}}' ".attribution.pr==\"mypr\" and .attribution.commit==\"$C\""
check user-cleared '{"attribution":{"commit":"","pr":""}}' '.attribution.commit=="" and .attribution.pr==""'
check null-commit '{"attribution":{"commit":null,"pr":""}}' ".attribution.commit==\"$C\" and .attribution.pr==\"\""
check null-both '{"attribution":{"commit":null,"pr":null}}' ".attribution.commit==\"$C\" and .attribution.pr==\"\""
check null-attribution '{"attribution":null}' ".attribution.commit==\"$C\""
check boolean-kept '{"attribution":{"commit":"m","includeCoAuthoredBy":false}}' '.attribution.includeCoAuthoredBy==false'
check other-null-kept '{"attribution":{"commit":"Custom","pr":null,"custom":null}}' '.attribution.commit=="Custom" and .attribution.pr=="" and (.attribution|has("custom")) and .attribution.custom==null'
check non-object '{"attribution":"x"}' '.attribution=="x"'
check keeps-other '{"permissions":{"allow":["Read"]},"attribution":{"commit":"m"}}' '.permissions.allow==["Read"]'
check statusline-merge '{"statusLine":{"command":"mine","refreshInterval":5}}' '.statusLine.command=="~/.claude/statusline.sh" and .statusLine.refreshInterval==5'
once=$(merge '{"attribution":{"commit":"mine"}}'); twice=$(merge "$once")
if [ "$once" = "$twice" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL idempotent"; fi
rm -r "$SCRATCH"
echo "passed=$pass failed=$fail"; [ "$fail" -eq 0 ]
