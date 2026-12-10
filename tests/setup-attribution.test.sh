#!/bin/bash
# setup.sh's user-settings merge: statusLine as before, attribution only where the user has none.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v jq >/dev/null || { echo "skip: jq missing"; exit 0; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/setup-attr.XXXXXX")
trap 'rm -r "$SCRATCH"' EXIT
export HOME="$SCRATCH/home"
unset CLAUDE_CONFIG_DIR
mkdir -p "$HOME/.claude"
SCRIPT_DIR="$REPO"
PYTHON=python3
ok() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*"; }
YELLOW= RESET=
info() { printf '%s\n' "$*"; }
{
  declare -f ok warn
  sed -n '/^# Add statusLine + attribution config/,/^# ─── 5a\./p' "$REPO/setup.sh"
} > "$SCRATCH/setup-settings.sh"
run_setup_settings() { bash -euo pipefail "$SCRATCH/setup-settings.sh"; }
{
  declare -f ok warn info
  sed -n '/^trash_ask_rules()/,/^trash_greenlight_managed()/p' "$REPO/setup.sh" | sed '$d'
  sed -n '/^# Add statusLine + attribution config/,/^# ─── 6\./p' "$REPO/setup.sh"
} > "$SCRATCH/setup-user-settings.sh"
export SCRIPT_DIR PYTHON YELLOW RESET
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
settings="$HOME/.claude/settings.json"
for number in 1e400 0.12345678901234567890123456789; do
  printf '{"untouched":%s,"hooks":{"Stop":[{"hooks":[{"type":"command","command":"~/.claude/hooks/agent-log.sh"}]}]}}\n' "$number" > "$settings"
  if output=$(bash -euo pipefail "$SCRATCH/setup-user-settings.sh" 2>&1) &&
     [[ "$output" != *warning:* ]] &&
     jq -e '.statusLine.padding == 2 and (has("hooks") | not)' "$settings" >/dev/null &&
     "$PYTHON" -c '
import json, sys
from decimal import Decimal
with open(sys.argv[1]) as settings:
    value = json.load(settings, parse_float=Decimal)["untouched"]
assert isinstance(value, Decimal) and value == Decimal(sys.argv[2]), value
' "$settings" "$number"; then
    pass=$((pass+1))
  else
    fail=$((fail+1))
    printf 'FAIL setup did not preserve the number %s\n' "$number"
  fi
done
for invalid in '' '{' '[]' '{} {}' '{"value":NaN}'; do
  printf '%s' "$invalid" > "$SCRATCH/invalid"
  cp "$SCRATCH/invalid" "$settings"
  if output=$(bash -euo pipefail "$SCRATCH/setup-user-settings.sh" 2>&1) &&
     cmp -s "$settings" "$SCRATCH/invalid" &&
     [[ "$output" == *warning:* ]]; then
    pass=$((pass+1))
  else
    fail=$((fail+1))
    printf 'FAIL malformed settings (%q)\n' "$invalid"
  fi
done
rm -f "$settings".megavibe-backup.*
mkdir "$SCRATCH/no-jq"
printf '{"untouched":1e400}\n' > "$SCRATCH/no-jq-original"
cp "$SCRATCH/no-jq-original" "$settings"
if output=$(PATH="$SCRATCH/no-jq" /bin/bash -euo pipefail "$SCRATCH/setup-settings.sh" 2>&1) &&
   [[ "$output" == *'Python or jq not available'* ]] &&
   cmp -s "$settings" "$SCRATCH/no-jq-original"; then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL setup did not skip settings without jq"
fi
printf 'sentinel\n' > "$SCRATCH/sentinel"
ln -s "$SCRATCH/sentinel" "$settings.tmp"
printf '{"attribution":{"commit":"mine"}}\n' > "$SCRATCH/linked.json"
chmod 640 "$SCRATCH/linked.json"
rm "$settings"
ln -s "$SCRATCH/linked.json" "$settings"
if run_setup_settings >/dev/null && [[ -L "$settings" && -L "$settings.tmp" ]] &&
   [[ $(cat "$SCRATCH/sentinel") == sentinel ]] &&
   jq -e '.attribution.commit == "mine" and .statusLine.padding == 2' "$settings" >/dev/null; then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL linked settings with stale staging link"
fi
backups=("$settings".megavibe-backup.*)
if [[ ${#backups[@]} -eq 1 ]] && "$PYTHON" -c '
import os, stat, sys
target, backup = sys.argv[1:]
assert stat.S_IMODE(os.stat(target).st_mode) == 0o640
assert stat.S_IMODE(os.stat(backup).st_mode) == 0o600
' "$settings" "${backups[0]}" &&
   [[ $(cat "${backups[0]}") == '{"attribution":{"commit":"mine"}}' ]] &&
   output=$(run_setup_settings) && [[ "$output" == *already* ]]; then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL private backup, preserved mode, or idempotent rerun"
fi
rm "$settings"
printf '%s\n' '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"~/.claude/hooks/agent-log.sh"}]}]}}' > "$settings"
cp "$settings" "$SCRATCH/locked-original"
if "$PYTHON" - "$SCRATCH" "$settings" <<'PY'
import fcntl
from pathlib import Path
import subprocess
import sys

scratch, settings = map(Path, sys.argv[1:])
with (settings.parent / ".settings.json.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    result = subprocess.run(
        ["bash", "-euo", "pipefail", scratch / "setup-user-settings.sh"],
        capture_output=True, text=True, check=True, timeout=20,
    )
    assert "settings are locked" in result.stderr, result.stderr
    assert settings.read_bytes() == (scratch / "locked-original").read_bytes()
PY
then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL setup bypassed the settings lock"
fi
if bash -euo pipefail "$SCRATCH/setup-user-settings.sh" >/dev/null &&
   jq -e '.statusLine.padding == 2 and (has("hooks") | not)' "$settings" >/dev/null; then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL legacy-hook cleanup after lock release"
fi
rm "$settings"
if run_setup_settings >/dev/null &&
   jq -e '.statusLine.padding == 2' "$settings" >/dev/null; then
  pass=$((pass+1))
else
  fail=$((fail+1))
  echo "FAIL creating settings after lock release"
fi
if [[ $(uname -s) == Darwin ]]; then
  printf '{}\n' > "$settings"
  chmod 644 "$settings"
  chmod +a 'nobody deny read' "$settings"
  acl_before=$(ls -le "$settings" | sed -n '2,$p')
  if run_setup_settings >/dev/null &&
     [[ "$acl_before" == *'deny read'* && $(ls -le "$settings" | sed -n '2,$p') == "$acl_before" ]] &&
     jq -e '.statusLine.padding == 2' "$settings" >/dev/null; then
    pass=$((pass+1))
  else
    fail=$((fail+1))
    echo "FAIL settings update dropped the macOS ACL"
  fi
else
  echo "skip: macOS settings ACL"
fi
echo "passed=$pass failed=$fail"; [ "$fail" -eq 0 ]
