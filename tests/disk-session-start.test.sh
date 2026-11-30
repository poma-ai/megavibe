#!/bin/bash
# Scratch-only SessionStart timing: no real disk probes or snapshot actions.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-session-start.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" FIXTURE="$T"
mkdir -p "$MEGAVIBE_HOME/scripts" "$T/project/.agent"
cat > "$MEGAVIBE_HOME/scripts/disk-watch.sh" <<'STUB'
#!/bin/bash
case "$1" in
  level) echo CRITICAL ;;
  hygiene) sleep 29 & child=$!; echo "$child" > "$FIXTURE/child.pid"; wait "$child"; echo hygiene ;;
  check) sleep 2; echo 'disk: CRITICAL fixture' ;;
  footprint) echo 'megavibe: fixture footprint' ;;
esac
STUB
chmod +x "$MEGAVIBE_HOME/scripts/disk-watch.sh"
cd "$T/project"
python3 - "$REPO/template/.claude/hooks/disk-check.sh" <<'PY'
import os, selectors, signal, subprocess, sys, time
from pathlib import Path
start = time.monotonic()
p = subprocess.Popen(['bash', sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, start_new_session=True)
p.stdin.write(b'{"session_id":"timing-fixture","hook_event_name":"SessionStart"}')
p.stdin.close()
selector = selectors.DefaultSelector()
selector.register(p.stdout, selectors.EVENT_READ)
early = p.stdout.read1(65536) if selector.select(2) else b''
try:
    p.wait(timeout=30)
    output = early + p.stdout.read()
finally:
    if p.poll() is None:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
elapsed = time.monotonic() - start
checks = {
    'critical warning precedes optional diagnostics': b'CRITICAL' in early,
    'shared deadline leaves margin under the 30-second hook timeout': elapsed < 27,
    'warning is recorded after delivery': Path('.agent/LOGS/.disk-level.timing-fixtu').read_text() == 'CRITICAL',
    'timeout is reported as incomplete': b'incomplete' in output,
}
childfile = Path(os.environ['FIXTURE']) / 'child.pid'
if childfile.exists():
    child = int(childfile.read_text())
    time.sleep(.1)
    try:
        os.kill(child, 0)
        alive = True
    except ProcessLookupError:
        alive = False
    checks['diagnostic timeout reaps its process group'] = not alive
for name, ok in checks.items():
    print(f'{"PASS" if ok else "FAIL"}: {name}')
print(f'SessionStart elapsed: {elapsed:.1f}s')
sys.exit(not all(checks.values()))
PY
