#!/bin/bash
# Nested diagnostic supervisors must propagate cancellation to their own probes.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-diagnostic-timeout.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" FIXTURE="$T"
mkdir -p "$MEGAVIBE_HOME/scripts" "$T/bin"
REAL_GIT=$(command -v git); export REAL_GIT
cp "$REPO/scripts/disk-watch.sh" "$MEGAVIBE_HOME/scripts/"
cat > "$T/bin/git" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$T/bin/git"
export PATH="$T/bin:$PATH"
cat > "$MEGAVIBE_HOME/scripts/disk-snapshots.py" <<'STUB'
import os
from pathlib import Path
import subprocess
p = subprocess.Popen(['sleep', '29'])
(Path(os.environ['FIXTURE']) / 'probe.pid').write_text(str(p.pid))
p.wait()
STUB
cd "$T"
python3 - <<'PY'
import os, signal, subprocess, time
from pathlib import Path
p = subprocess.Popen(['bash', os.environ['MEGAVIBE_HOME'] + '/scripts/disk-watch.sh', 'hygiene'],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
probe_file = Path('probe.pid')
child = None
try:
    until = time.monotonic() + 3
    while not probe_file.exists() and time.monotonic() < until:
        time.sleep(.02)
    assert probe_file.exists(), 'probe did not start'
    child = int(probe_file.read_text())
    os.killpg(p.pid, signal.SIGTERM)
    p.wait(timeout=2)
    time.sleep(.4)
    try:
        os.kill(child, 0)
        alive = True
    except ProcessLookupError:
        alive = False
    assert not alive, 'nested diagnostic probe survived cancellation'
    print('PASS: cancellation reaps nested diagnostic process groups')
finally:
    if p.poll() is None:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
    if child is not None:
        try:
            # This is the process group created exclusively by this fixture.
            os.killpg(os.getpgid(child), signal.SIGKILL)
        except ProcessLookupError:
            pass
PY

# A child deadline must not look like a complete, empty incoming-object scan.
cp "$REPO/scripts/git-incoming.py" "$MEGAVIBE_HOME/scripts/"
printf 'pass\n' > "$MEGAVIBE_HOME/scripts/disk-snapshots.py"
mkdir "$T/repo"
"$REAL_GIT" -C "$T/repo" init -q
mkdir "$T/repo/.git/objects/tmp_objdir-incoming-leftover"
printf fixture > "$T/repo/.git/objects/tmp_objdir-incoming-leftover/obj"
cat > "$T/bin/git" <<'STUB'
#!/bin/sh
sleep "${GIT_DELAY:-1}"
exec "$REAL_GIT" "$@"
STUB
cd "$T/repo"
python3 "$MEGAVIBE_HOME/scripts/git-incoming.py" report . > "$T/direct"
grep -q 'git incoming: 1 directories' "$T/direct"
bash "$MEGAVIBE_HOME/scripts/disk-watch.sh" hygiene > "$T/report" 2>&1
grep -q 'git incoming: inspection incomplete' "$T/report" || {
  echo 'FAIL: incoming scan timeout was silent'; exit 1;
}
grep -Fq "$PWD" "$T/report"
GIT_DELAY=3 bash "$MEGAVIBE_HOME/scripts/disk-watch.sh" hygiene > "$T/report" 2>&1
grep -q 'git incoming: inspection incomplete' "$T/report" || {
  echo 'FAIL: repository probe timeout was silent'; exit 1;
}
[ -f .git/objects/tmp_objdir-incoming-leftover/obj ]
printf 'PASS: incoming scan and repository probe deadlines report incompleteness; files preserved\n'

# The sibling snapshot supervisor must also report its own shorter deadline.
cat > "$T/bin/git" <<'STUB'
#!/bin/sh
exit 1
STUB
printf 'import time; time.sleep(27)\n' > "$MEGAVIBE_HOME/scripts/disk-snapshots.py"
bash "$MEGAVIBE_HOME/scripts/disk-watch.sh" hygiene > "$T/report" 2>&1
grep -q 'disk snapshots: inspection incomplete' "$T/report" || {
  echo 'FAIL: snapshot scan timeout was silent'; exit 1;
}
printf 'PASS: snapshot child deadline reports incompleteness\n'
