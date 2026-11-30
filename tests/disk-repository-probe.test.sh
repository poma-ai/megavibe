#!/bin/bash
# Failed Git discovery must reach periodic/startup reports, even on a healthy disk.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-repository-probe.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" TMPDIR="$T/tmp"
export CLAUDE_CODE_TMPDIR="$TMPDIR" MEGAVIBE_DISK_WATCH=1
export MEGAVIBE_DISK_WARN_GB=40 MEGAVIBE_DISK_CRIT_GB=8
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$MEGAVIBE_HOME/scripts" "$T/bin" "$TMPDIR"
cp "$REPO/scripts/"{disk-watch.sh,git-incoming.py,disk-snapshots.py,scratch-root.sh} "$MEGAVIBE_HOME/scripts/"
REAL_GIT=$(command -v git); export REAL_GIT
cat > "$T/bin/git" <<'STUB'
#!/bin/bash
if [ -n "${PROBE_FAILURE_RC:-}" ]; then
  echo 'fatal: fixture repository probe failure' >&2
  exit "$PROBE_FAILURE_RC"
fi
# Root can read chmod(000) metadata; simulate Git's actual discovery failure there.
if [ -n "${UNREADABLE_REPO:-}" ] && [ "$1" = -C ]; then
  case "$2" in "$UNREADABLE_REPO"|"$UNREADABLE_REPO"/*)
    echo 'fatal: not a git repository (or any of the parent directories): .git' >&2
    exit 128 ;;
  esac
fi
exec "$REAL_GIT" "$@"
STUB
cat > "$T/bin/df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 200000000 100000000 100000000 50%% /\n'
STUB
cat > "$T/bin/tmutil" <<'STUB'
#!/bin/sh
# No local snapshots; this test must never invoke the real tmutil.
[ "$1" = listlocalsnapshots ]
STUB
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
python3 - "$REPO" "$T" <<'PY'
import os
from pathlib import Path
import subprocess
import sys

source, fixture = map(Path, sys.argv[1:])
fixture = fixture.resolve()
installed = Path(os.environ['MEGAVIBE_HOME']) / 'scripts'
commands = {
    'hygiene': ['bash', str(installed / 'disk-watch.sh'), 'hygiene'],
    'SessionStart': ['bash', str(source / 'template/.claude/hooks/disk-check.sh')],
}
passed = failed = 0

def check(label, cwd, expected='', path=None):
    global passed, failed
    for name, command in commands.items():
        result = subprocess.run(command, cwd=cwd, input='{}', text=True,
                                capture_output=True, timeout=30)
        ok = result.returncode == 0 and not result.stderr
        if expected:
            ok = ok and expected in result.stdout and str(path) in result.stdout
        else:
            ok = ok and not result.stdout
        if ok:
            passed += 1
        else:
            failed += 1
        print(f'{"PASS" if ok else "FAIL"}: {name}: {label}')
        if not ok:
            print(f'  exit={result.returncode}; stdout={result.stdout!r}; stderr={result.stderr!r}')

plain = fixture / 'plain'
repo = fixture / 'repository'
nested = repo / 'nested'
personal = Path(os.environ['MEGAVIBE_HOME']) / 'personal'
for path in (plain, repo, nested, personal):
    (path / '.agent').mkdir(parents=True)
check('ordinary non-repositories stay silent', plain)

subprocess.run(['git', '-C', str(repo), 'init', '-q'], check=True)
check('healthy repository without leftovers stays silent', repo)
incoming = repo / '.git/objects/tmp_objdir-incoming-leftover/obj'
incoming.parent.mkdir()
incoming.write_text('retained fixture')
check('healthy repository reports retained objects', repo, 'git incoming: 1 directories', incoming.parent)

incomplete = 'git incoming: inspection incomplete'
config = repo / '.git/config'
original = config.read_bytes()
config.write_text('[core\n')
for path in (repo, nested):
    check('malformed Git configuration is not a non-repository', path, incomplete, path)
config.write_bytes(original)

metadata = repo / '.git'
metadata.chmod(0)
try:
    if os.access(config, os.R_OK):
        os.environ['UNREADABLE_REPO'] = str(repo)
    for path in (repo, nested):
        check('inaccessible Git metadata is not a non-repository', path, incomplete, path)
finally:
    metadata.chmod(0o755)
    os.environ.pop('UNREADABLE_REPO', None)
assert incoming.read_text() == 'retained fixture', 'inspection changed retained objects'
check('inspection recovers after metadata access is restored', repo, 'git incoming: 1 directories', incoming.parent)

bare = fixture / 'bare.git'
subprocess.run(['git', 'init', '--bare', '-q', str(bare)], check=True)
(bare / '.agent').mkdir()
bare_incoming = bare / 'objects/tmp_objdir-incoming-leftover/obj'
bare_incoming.parent.mkdir()
bare_incoming.write_text('retained bare fixture')
head = bare / 'HEAD'
head.chmod(0)
try:
    if os.access(head, os.R_OK):
        os.environ['UNREADABLE_REPO'] = str(bare)
    check('inaccessible bare metadata is not a non-repository', bare, incomplete, bare)
finally:
    head.chmod(0o644)
    os.environ.pop('UNREADABLE_REPO', None)
assert bare_incoming.read_text() == 'retained bare fixture'
check('bare inspection recovers after access is restored', bare, 'git incoming: 1 directories', bare_incoming.parent)

subprocess.run(['git', '-C', str(personal), 'init', '-q'], check=True)
personal_config = personal / '.git/config'
personal_original = personal_config.read_bytes()
personal_config.write_text('[core\n')
check('optional memory repository probe failures name its path', plain, incomplete, personal)
personal_config.write_bytes(personal_original)

for code in ('1', '128'):
    os.environ['PROBE_FAILURE_RC'] = code
    check(f'exit {code} alone cannot establish a non-repository', plain, incomplete, plain)
os.environ.pop('PROBE_FAILURE_RC')
check('ordinary non-repositories remain silent after recovery', plain)
print(f'{passed} passed, {failed} failed')
sys.exit(bool(failed))
PY
