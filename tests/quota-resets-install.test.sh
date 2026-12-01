#!/usr/bin/env bash
# Exercise the real helper-copy loops only, never setup or launcher side effects.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/quota-install.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_NOW=1800000000 MEGAVIBE_USAGE_FILE="$T/no-usage" MEGAVIBE_CODEX_HOME="$T/no-codex"
mkdir -p "$HOME" "$T/bin"
export QUOTA_TRIPWIRE="$T/called"
for cli in codex claude curl wget gh; do
  printf '#!/bin/sh\necho called >> "$QUOTA_TRIPWIRE"\nexit 99\n' > "$T/bin/$cli"
  chmod +x "$T/bin/$cli"
done
export PATH="$T/bin:$PATH"
PASS=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else printf 'FAIL: %s\n' "$1"; exit 1; fi; }
for entry in setup.sh megavibe; do
  export MEGAVIBE_HOME="$T/$entry" MEGAVIBE_QUOTA_DIR="$T/$entry/personal/quota-resets"
  mkdir -p "$MEGAVIBE_HOME/scripts"
  python3 - "$REPO/$entry" > "$T/copy.sh" <<'PY'
import sys
from pathlib import Path
s = Path(sys.argv[1]).read_text()
# The copy operation is a stub; the installed file list and loop are production code.
print('atomic_install() { cp "$1" "$2" && chmod "$3" "$2"; }')
start = s.index('  for _py in ') if sys.argv[1].endswith('setup.sh') else s.index('    for _s in "$REPO_DIR/scripts/"*.py')
end = s.index('\n' + ('  ' if sys.argv[1].endswith('setup.sh') else '    ') + 'done', start)
print(s[start:end] + '\ndone')
PY
  SCRIPT_DIR="$REPO" REPO_DIR="$REPO" bash "$T/copy.sh"
  SCRIPT_DIR="$REPO" REPO_DIR="$REPO" bash "$T/copy.sh"
  check "$entry installs both helpers on repeat" '[ -x "$MEGAVIBE_HOME/scripts/quota-resets.sh" ] && [ -x "$MEGAVIBE_HOME/scripts/quota-resets.py" ]'
  bash "$MEGAVIBE_HOME/scripts/quota-resets.sh" add codex upgrade-credit 1800001800
  # Isolate unrelated tick services; execute the installed tick and quota helpers.
  for helper in claude-auth-check.sh usage-route.sh amass-gate.sh sessions.sh; do
    printf '#!/bin/sh\nexit 0\n' > "$MEGAVIBE_HOME/scripts/$helper"
  done
  TICK_REPOS='' TICK_LINEAR=0 MEGAVIBE_TICK_CONF="$T/no-conf" bash "$MEGAVIBE_HOME/scripts/tick.sh" > "$T/tick"
  check "$entry installed tick emits reminder" 'grep -Eq "USER ACTION ONLY.*upgrade-credit" "$T/tick" && ! grep -Eq "reminder check failed" "$T/tick"'
done
check 'no provider or network calls' '[ ! -e "$QUOTA_TRIPWIRE" ]'
printf 'quota-resets-install: %s passed, 0 failed\n' "$PASS"
