#!/bin/bash
# Registry access failures must reach the scratch-budget check, not become zero.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/project-storage.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'chmod -R u+rwX "$T"; rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/registry" TMPDIR="$T/tmp" REPO
export CLAUDE_CODE_SESSION_ID=fixture MEGAVIBE_SCRATCH_BUDGET_GB=2
mkdir -p "$HOME" "$TMPDIR" "$T/scripts" "$T/bin" "$T/registered"
mkdir -p "$HOME/.megavibe" "$T/project/.agent/LOGS"
ln -s "$T/scripts" "$HOME/.megavibe/scripts"
cp "$REPO/scripts/project-storage.py" "$REPO/scripts/disk-watch.sh" "$T/scripts/"
# Keep discovery in this fixture; only the actual registry contributes usage.
cat > "$T/scripts/scratch-root.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "$TMPDIR"
STUB
cat > "$T/scripts/scratch-own.sh" <<'STUB'
#!/bin/bash
exit 0
STUB
cat > "$T/bin/du" <<'STUB'
#!/bin/bash
printf '%s\t%s\n' "${FIXTURE_KB:-3145728}" "${*: -1}"
STUB
cat > "$T/bin/df" <<'STUB'
#!/bin/bash
[ "${FIXTURE_DF_UNKNOWN:-0}" = 0 ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fixture 104857600 10485760 94371840 10%% /\n'
STUB
cat > "$T/bin/git" <<'STUB'
#!/bin/bash
echo 'fatal: not a git repository (or any of the parent directories): .git' >&2
exit 128
STUB
# Hygiene is independent of scratch accounting. Never probe real snapshots.
printf 'pass\n' > "$T/scripts/disk-snapshots.py"
chmod +x "$T/scripts/"*.sh "$T/bin/"*
export PATH="$T/bin:$PATH"
python3 - "$T" <<'PY'
import os
import json
from pathlib import Path
import subprocess
import sys

base = Path(sys.argv[1])
registry = base / 'registry'
ledger = registry / 'storage.jsonl'
storage = [sys.executable, str(base / 'scripts/project-storage.py')]
budget = ['bash', str(base / 'scripts/disk-watch.sh'), 'scratch', '--kb', 'fixture']
hooks = Path(os.environ['REPO']) / 'template/.claude/hooks'
project = base / 'project'
logs = project / '.agent/LOGS'
passed = failed = 0


def run(args, **kwargs):
    return subprocess.run(args, text=True, capture_output=True, timeout=10, **kwargs)


def check(ok, message):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        print('FAIL: ' + message)


def paths():
    return run(storage + ['paths', 'fixture'])


def start(**fields):
    return run(['bash', str(hooks / 'disk-check.sh')], cwd=project,
               input=json.dumps(dict(session_id='fixture', hook_event_name='SessionStart', **fields)))


def periodic():
    stamp = logs / '.disk-stamp.fixture'
    stamp.touch()
    os.utime(stamp, (1, 1))
    return run(['bash', str(hooks / 'disk-midsession.sh')], cwd=project, env=dict(
        os.environ, DISK_SCRIPT=str(base / 'scripts/disk-watch.sh'), DISK_SESSION_ID='fixture',
        DISK_LEVEL_FILE=str(logs / '.disk-level.fixture'), DISK_STAMP_FILE=str(stamp), DISK_MINS='5'))


def stop(**fields):
    result = run(['bash', str(hooks / 'watch-background.sh')], cwd=project,
                 input=json.dumps(dict(session_id='fixture', hook_event_name='Stop',
                                       background_tasks=[], **fields)))
    check(result.returncode == 0, 'Stop hook exits successfully')
    return json.loads(result.stdout or '{}')


for parent_exists in (False, True):
    if parent_exists:
        registry.mkdir()
    result = paths()
    check(result.returncode == 0 and not result.stdout and not result.stderr,
          f'absent registry is empty (parent exists: {parent_exists})')

subprocess.run(storage + ['register', str(base / 'registered')], check=True)
original = ledger.read_bytes()
result = paths()
check(result.returncode == 0 and result.stdout.strip() == str(base / 'registered'),
      'readable registry returns the registered directory')
result = run(budget)
check(result.returncode == 3 and 'scratch: 3.0 GB' in result.stdout,
      'readable registry contributes 3 GiB and exceeds the budget')

if os.geteuid() == 0:
    print('SKIP: permission denial requires an unprivileged test user')
else:
    # Exercise both denied traversal and denied file reads. Restore permissions
    # before asserting fixture integrity or leaving, including on subprocess errors.
    for target in (registry, ledger):
        mode = target.stat().st_mode & 0o777
        target.chmod(0)
        try:
            result = paths()
            check(result.returncode == 2 and not result.stdout
                  and 'incomplete' in result.stderr and 'Permission denied' in result.stderr,
                  f'inaccessible {target.name} reports an incomplete registry (exit {result.returncode})')
            result = run(budget)
            check(result.returncode == 4 and 'measurement incomplete' in result.stdout,
                  f'inaccessible {target.name} makes the budget unknown (exit {result.returncode})')
            for hook in (start, periodic):
                result = hook()
                check(result.returncode == 0 and 'measurement incomplete' in result.stdout,
                      f'{hook.__name__} surfaces inaccessible {target.name}')
            result = stop()
            check('decision' not in result and 'measurement incomplete' in result.get('systemMessage', ''),
                  f'Stop reports inaccessible {target.name} without blocking')
        finally:
            target.chmod(mode)
        check(ledger.read_bytes() == original, 'access failure preserves registry contents')
        result = run(budget)
        check(result.returncode == 3 and 'scratch: 3.0 GB' in result.stdout
              and 'incomplete' not in result.stdout,
              'restored access restores the complete over-budget reading')

# Interrupted appends must not hide valid, identity-checked usage from any hook.
with ledger.open('ab') as stream:
    stream.write(b'{"path":')
torn = ledger.read_bytes()
result = run(budget)
check(result.returncode == 3 and result.stdout.startswith('3145728\t')
      and 'at least 3.0 GB' in result.stdout and 'measurement incomplete' in result.stdout,
      'validated over-budget usage survives a torn storage record')
result = start()
check(result.returncode == 0 and '3.0 GB' in result.stdout
      and 'measurement incomplete' in result.stdout,
      'SessionStart surfaces validated usage and the incomplete registry on a healthy disk')
os.environ['FIXTURE_DF_UNKNOWN'] = '1'
result = start()
check(result.returncode == 0 and '3.0 GB' in result.stdout
      and 'measurement incomplete' in result.stdout,
      'an unavailable free-space reading does not hide the scratch warning at SessionStart')
del os.environ['FIXTURE_DF_UNKNOWN']
result = periodic()
check(result.returncode == 0 and 'Session scratch over budget' in result.stdout
      and '3.0 GB' in result.stdout and 'measurement incomplete' in result.stdout,
      'periodic hook warns from validated usage despite a torn record')
result = stop()
check(result.get('decision') == 'block' and '3.0 GB' in result.get('reason', '')
      and 'measurement incomplete' in result.get('reason', ''),
      'Stop blocks once from validated over-budget usage despite a torn record')
check('decision' not in stop(), 'same validated subtotal does not repeatedly block Stop')
result = periodic()
check('Session scratch over budget' not in result.stdout and 'measurement incomplete' in result.stdout,
      'unchanged usage keeps the warning latch but does not hide the incomplete measurement')

os.environ['FIXTURE_KB'] = '3500000'
check(stop().get('decision') == 'block', 'validated growth of 256 MiB rearms Stop')
os.environ['FIXTURE_KB'] = '4194304'
check('Session scratch over budget' in periodic().stdout,
      'validated growth of 1 GiB rearms the periodic warning')

# An unknown remainder is not proof of an overage or a recovery. Keep latches.
os.environ['FIXTURE_KB'] = '1048576'
for hook in (start, periodic):
    result = hook()
    check(result.returncode == 0 and 'measurement incomplete' in result.stdout
          and '1.0 GB' in result.stdout and 'over budget' not in result.stdout,
          f'{hook.__name__} surfaces incomplete below-budget usage without claiming an overage')
result = stop()
check('decision' not in result and 'measurement incomplete' in result.get('systemMessage', ''),
      'Stop reports uncertainty without blocking when validated usage is below budget')
check((logs / '.scratch-stopped.fixture').is_file()
      and (logs / '.scratch-stopped.fixture').read_text() == '3500000'
      and (logs / '.scratch-reported.fixture').is_file()
      and (logs / '.scratch-reported.fixture').read_text() == '4194304',
      'incomplete below-budget readings preserve both growth latches')
check(ledger.read_bytes() == torn and (base / 'registered').is_dir(),
      'hooks leave the torn registry and registered directory intact')

for field in ({'agent_id': 'reader'}, {'transcript_path': '/fixture/subagents/agent-reader.jsonl'}):
    check(not start(**field).stdout and not stop(**field), 'subagent hooks stay silent')
check(not stop(stop_hook_active=True), 'recursive Stop stays silent')
os.environ['MEGAVIBE_DISK_WATCH'] = '0'
check(not start().stdout and not stop(), 'disk-watch opt-out stays silent')
del os.environ['MEGAVIBE_DISK_WATCH']
os.environ['MEGAVIBE_SCRATCH_BUDGET_GB'] = '0'
check(not start().stdout and not periodic().stdout and not stop(), 'zero budget stays silent')
os.environ['MEGAVIBE_SCRATCH_BUDGET_GB'] = '2'

ledger.write_bytes(original)
check(not start().stdout and not periodic().stdout and not stop(),
      'complete below-budget readings are silent after registry repair')
check(not (logs / '.scratch-stopped.fixture').exists()
      and not (logs / '.scratch-reported.fixture').exists(),
      'complete below-budget readings clear growth latches')

print(f'{passed} passed, {failed} failed')
sys.exit(bool(failed))
PY
