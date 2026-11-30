#!/bin/bash
# All system probes, including thinning, are stubs in a scratch HOME/PATH.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-snapshots.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" FIXTURE="$T"
export PATH="$T/bin:$PATH"
mkdir -p "$HOME/.claude" "$MEGAVIBE_HOME" "$T/bin"
cat > "$T/bin/uname" <<'EOF'
#!/bin/sh
echo Darwin
EOF
cat > "$T/bin/df" <<'EOF'
#!/bin/bash
[ "${BAD_DF:-0}" = 0 ] || exit 1
free=${FREE_GB:-10}
[ ! -f "$FIXTURE/thinned" ] || free=30
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 104857600 83886080 %s 80%% /\n' "$((free * 1048576))"
EOF
cat > "$T/bin/du" <<'EOF'
#!/bin/bash
[ "${BAD_DU:-0}" = 0 ] || exit 1
printf '%s\t/System/Volumes/Data\n' "$((${VISIBLE_GB:-50} * 1048576))"
EOF
cat > "$T/bin/diskutil" <<'EOF'
#!/bin/bash
[ "${BAD_ESTIMATE:-0}" = 0 ] || exit 1
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>PurgeableSpace</key><integer>%s</integer></dict></plist>\n' "$((${PURGEABLE_GB:-30} * 1073741824))"
EOF
cat > "$T/bin/tmutil" <<'EOF'
#!/bin/bash
case "$1" in
  listlocalsnapshots)
    [ "${NO_SNAPSHOTS:-0}" = 0 ] || exit 0
    echo com.apple.TimeMachine.2026-01-01-010101.local ;;
  destinationinfo)
    [ "${NO_DESTINATION:-0}" = 0 ] || exit 1
    echo 'ID : fixture-destination' ;;
  latestbackup)
    [ "${BAD_BACKUP:-0}" = 0 ] || { echo unavailable; exit 0; }
    python3 -c 'import datetime, os; print("/fixture/" + (datetime.datetime.now() - datetime.timedelta(seconds=int(os.environ.get("BACKUP_AGE", "1800")))).strftime("%Y-%m-%d-%H%M%S"))' ;;
  thinlocalsnapshots)
    printf '%s\n' "$*" >> "$FIXTURE/calls"
    sleep "${THIN_DELAY:-0}"
    [ "${THIN_FAIL:-0}" = 0 ] || exit 1
    touch "$FIXTURE/thinned" ;;
  *) exit 9 ;;
esac
EOF
chmod +x "$T/bin/"*
PASS=0 FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf 'FAIL: %s\n' "$1"; fi; }
reset_case() {
  # Only fixture state is removed; never touch real snapshots or Trash.
  rm -f "$T/calls" "$T/thinned" "$MEGAVIBE_HOME"/snapshot-*.json "$MEGAVIBE_HOME"/snapshot-*.jsonl
  printf '{"env":{"MEGAVIBE_THIN_LOCAL_SNAPSHOTS":"%s"}}\n' "$1" > "$HOME/.claude/settings.json"
}
probe() { python3 "$REPO/scripts/disk-snapshots.py" --periodic >"$T/out"; }
reset_case 0
MEGAVIBE_THIN_LOCAL_SNAPSHOTS=1 probe
check 'environment alone cannot enable thinning' '[ ! -f "$T/calls" ]'
check 'off reports command and automatic expiry' 'grep -q "sudo tmutil thinlocalsnapshots / 10000000000 4" "$T/out" && grep -q "about a day" "$T/out"'
probe
check 'unchanged level is silent' '[ ! -s "$T/out" ]'
FREE_GB=5 probe
check 'level change reports again' 'grep -q "Time Machine" "$T/out"'
for condition in 'FREE_GB=60' 'BAD_DF=1' 'NO_SNAPSHOTS=1' 'BAD_ESTIMATE=1' 'PURGEABLE_GB=1' 'BAD_DU=1' 'VISIBLE_GB=79' 'NO_DESTINATION=1' 'BACKUP_AGE=7200' 'BACKUP_AGE=-300' 'BAD_BACKUP=1'; do
  reset_case 1
  env "$condition" python3 "$REPO/scripts/disk-snapshots.py" --periodic >"$T/out"
  check "no thinning with $condition" '[ ! -f "$T/calls" ]'
done
reset_case 1
probe
check 'all prerequisites permit exactly one thin with urgency 4' '[ "$(cat "$T/calls" 2>/dev/null)" = "thinlocalsnapshots / 10000000000 4" ]'
check 'freed space is measured and logged' 'grep -q "20.0 GiB" "$T/out" && grep -q "freed_bytes" "$MEGAVIBE_HOME/snapshot-actions.jsonl"'
probe
check 'same snapshots do not trigger repeated thinning or reports' '[ "$(wc -l < "$T/calls" | tr -d " ")" = 1 ] && ! grep -q "freed" "$T/out"'
reset_case 1
THIN_FAIL=1 probe
check 'failed thinning is reported without claiming freed space' 'grep -q "thinning failed" "$T/out" && ! grep -q "freed" "$T/out"'
THIN_FAIL=1 probe
check 'failed thinning does not retry each tick' '[ "$(wc -l < "$T/calls" | tr -d " ")" = 1 ]'
reset_case 1
(cd "$T" && bash "$REPO/scripts/disk-watch.sh" hygiene) >"$T/out"
check 'periodic disk hygiene invokes the guarded thinning mechanism' '[ -f "$T/calls" ] && grep -q "20.0 GiB freed" "$T/out"'
# Damaged attempt history is retained, with useful read-only diagnostics on every tick.
reset_case 1
printf '{' > "$MEGAVIBE_HOME/snapshot-state.json"
for attempt in 1 2; do
  probe
  check "damaged state still inspects snapshots ($attempt)" 'grep -q "1 local snapshot" "$T/out"'
  check "damaged state identifies recovery and inhibits thinning ($attempt)" 'grep -q "snapshot-state.json" "$T/out" && grep -q "restore" "$T/out" && [ ! -f "$T/calls" ]'
  check "damaged state remains intact ($attempt)" '[ "$(cat "$MEGAVIBE_HOME/snapshot-state.json")" = "{" ]'
done
# Install roots must not provide independent thinning budgets for one user.
reset_case 1
MEGAVIBE_HOME="$T/install-a" probe
MEGAVIBE_HOME="$T/install-b" probe
check 'two installations share the same attempt record' '[ "$(wc -l < "$T/calls" | tr -d " ")" = 1 ]'
# A custom-root attempt from the previous version is imported without deleting it.
reset_case 1
probe
mkdir -p "$T/legacy-install"
cp "$MEGAVIBE_HOME/snapshot-state.json" "$T/legacy-install/snapshot-state.json"
reset_case 1
MEGAVIBE_HOME="$T/legacy-install" probe
check 'legacy attempt history suppresses a repeated thin' '[ ! -f "$T/calls" ]'
check 'legacy record is preserved' '[ -s "$T/legacy-install/snapshot-state.json" ]'
# An inaccessible parent must not make existing history look absent. Newer
# pathlib predicates suppress EACCES; exercise the actual periodic entrypoint.
reset_case 1
cp "$T/legacy-install/snapshot-state.json" "$T/expected-state.json"
chmod 000 "$T/legacy-install"
inspection_rc=0
MEGAVIBE_HOME="$T/legacy-install" python3 - "$REPO/scripts/disk-snapshots.py" >"$T/out" 2>&1 <<'PY' || inspection_rc=$?
from contextlib import ExitStack
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

script = sys.argv[1]
sys.argv = [script, '--periodic']
legacy = Path(os.environ['MEGAVIBE_HOME']) / 'snapshot-state.json'
def inaccessible(original):
    def access(path, *args, **kwargs):
        if path == legacy:
            raise PermissionError(13, 'Permission denied', str(path))
        return original(path, *args, **kwargs)
    return access

with ExitStack() as stack:
    # Root can bypass chmod(000); inject the equivalent access errors there.
    if os.access(legacy.parent, os.X_OK):
        for method in ('stat', 'read_text'):
            stack.enter_context(patch.object(Path, method, inaccessible(getattr(Path, method))))
    runpy.run_path(script, run_name='__main__')
PY
chmod 0755 "$T/legacy-install"
check 'inaccessible legacy parent retains read-only diagnostics' '[ "$inspection_rc" = 0 ] && grep -q "1 local snapshot" "$T/out" && grep -q "legacy-install/snapshot-state.json" "$T/out" && grep -q "Automatic thinning disabled" "$T/out"'
check 'inaccessible legacy parent cannot authorize another thin' '[ ! -f "$T/calls" ] && [ ! -e "$MEGAVIBE_HOME/snapshot-state.json" ]'
check 'inaccessible legacy history is preserved' 'cmp -s "$T/expected-state.json" "$T/legacy-install/snapshot-state.json"'
MEGAVIBE_HOME="$T/legacy-install" probe
check 'restoring history access still suppresses the prior attempt' '[ ! -f "$T/calls" ]'
reset_case 1
printf '{' > "$T/legacy-install/snapshot-state.json"
MEGAVIBE_HOME="$T/legacy-install" probe
check 'damaged legacy history also fails closed with diagnostics' '[ ! -f "$T/calls" ] && grep -q "1 local snapshot" "$T/out" && grep -q "legacy-install" "$T/out"'
# Concurrent installations cannot thin while another one holds the user lock.
reset_case 1
MEGAVIBE_HOME="$T/install-a" THIN_DELAY=2 probe &
worker=$!
for attempt in $(seq 1 100); do
  [ ! -f "$T/calls" ] || break
  sleep .05
done
MEGAVIBE_HOME="$T/install-b" python3 "$REPO/scripts/disk-snapshots.py" --periodic >"$T/other-out"
wait "$worker"
check 'concurrent installations share a lock' '[ "$(wc -l < "$T/calls" | tr -d " ")" = 1 ] && [ ! -s "$T/other-out" ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
