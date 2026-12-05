#!/usr/bin/env python3
"""Bounded Time Machine diagnostic; periodic thinning needs user-settings opt-in."""
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import time

GIB = 1073741824
AMOUNT = 10000000000


def run(*args, timeout=2):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL, timeout=timeout)


def disk(path):
    for line in run('df', '-Pk', path).decode().splitlines()[1:]:
        match = re.search(r'\s(\d+)\s+(\d+)\s+(-?\d+)\s+\d+%\s', line)
        if match:
            return tuple(int(n) * 1024 for n in match.groups())
    raise ValueError('unreadable disk usage')


def setting():
    # Only the user's settings file grants consent, never process or project env.
    try:
        config = json.loads((Path.home() / '.claude/settings.json').read_text())
        return config.get('env', {}).get('MEGAVIBE_THIN_LOCAL_SNAPSHOTS') == '1'
    except (OSError, ValueError, AttributeError):
        return False


def threshold(name, default):
    value = os.environ.get(name, '')
    return int(value) * GIB if value.isdecimal() and 0 < int(value) <= 999999 else default


def save(path, data):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(data))
    temporary.replace(path)


def eligible(size, shortfall):
    # Purgeable bytes alone include caches and do not establish snapshot retention.
    # Require a complete same-volume visible-usage scan to corroborate the gap.
    if size < 10 * GIB or size < shortfall / 2:
        return False
    _, used, _ = disk('/System/Volumes/Data')
    visible = int(run('du', '-skx', '/System/Volumes/Data').split()[0]) * 1024
    retained = min(size, max(0, used - visible))
    if retained < 10 * GIB or retained < shortfall / 2:
        return False
    destinations = run('tmutil', 'destinationinfo').decode()
    if not re.search(r'^\s*ID\s*:\s*\S+', destinations, re.M):
        return False
    latest = run('tmutil', 'latestbackup').decode().strip()
    stamps = re.findall(r'\d{4}-\d{2}-\d{2}-\d{6}', latest)
    if not stamps:
        return False
    completed = datetime.datetime.strptime(stamps[-1], '%Y-%m-%d-%H%M%S').timestamp()
    return 0 <= time.time() - completed < 7200


def inspect(periodic=False, state=None, state_path=None):
    snapshots = run('tmutil', 'listlocalsnapshots', '/').decode()
    count = sum(line.startswith('com.apple.TimeMachine.') for line in snapshots.splitlines())
    total, _, free = disk('/')
    warning = threshold('MEGAVIBE_DISK_WARN_GB', max(40 * GIB, total * 15 // 100))
    critical = min(threshold('MEGAVIBE_DISK_CRIT_GB', 8 * GIB), warning)
    level = 'CRITICAL' if free < critical else 'LOW' if free < warning else 'OK'
    notice = not periodic or state.get('level') != level
    estimate = 'retained bytes unknown (snapshot sizes overlap; count is not a byte estimate)'
    size = 0
    try:
        info = plistlib.loads(run('diskutil', 'info', '-plist', '/System/Volumes/Data'))
        # Purgeable is an upper bound, NOT space held exclusively by Time Machine.
        measured = info.get('PurgeableSpace')
        if type(measured) is int and measured >= 0:
            size = measured
            estimate = f'{size / GIB:.1f} GiB APFS purgeable (includes other data; snapshot share unknown)'
    except (OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException):
        pass
    if count and notice:
        print(f'Time Machine: {count} local snapshot(s); {estimate}. Deleted data may remain allocated after the Trash is emptied. macOS normally frees hourly snapshots within about a day, or sooner under pressure. Free space is established by df, not by deletion.', flush=True)
        print(f'User command, only if you choose to thin local snapshots: sudo tmutil thinlocalsnapshots / {AMOUNT} 4', flush=True)
    if not periodic:
        return
    state['level'] = level
    save(state_path, state)
    key = hashlib.sha256(snapshots.encode()).hexdigest()
    if (not count or free >= warning or not setting() or state.get('attempt') == key
            or key in state.get('attempts', [])):
        return
    try:
        allowed = eligible(size, warning - free)
    except (OSError, ValueError, subprocess.SubprocessError):
        allowed = False
    if not allowed:
        if notice:
            print('Time Machine: automatic thinning skipped; need a complete large retention estimate, a configured destination and a completed backup less than 2 hours old.', flush=True)
        return
    # The lock serializes sessions. Persist before starting so interruption or a
    # permission failure cannot turn each tool tick into another thinning attempt.
    attempts = set(state.get('attempts', []))
    if state.get('attempt'):
        attempts.add(state['attempt'])
    attempts.add(key)
    state['attempts'] = sorted(attempts)
    state['attempt'] = key
    save(state_path, state)
    with (state_path.parent / 'snapshot-actions.jsonl').open('a') as log:
        log.write(json.dumps(dict(time=time.time(), action='thin-start', bytes=AMOUNT)) + '\n')
        log.flush()
        try:
            run('tmutil', 'thinlocalsnapshots', '/', str(AMOUNT), '4', timeout=8)
        except (OSError, subprocess.SubprocessError):
            log.write(json.dumps(dict(time=time.time(), action='thin-failed')) + '\n')
            print('Time Machine: automatic thinning failed or timed out; inspect permissions. No automatic retry for these snapshots.', flush=True)
            return
        try:
            freed = max(0, disk('/')[2] - free)
        except (OSError, ValueError, subprocess.SubprocessError):
            freed = None
        log.write(json.dumps(dict(time=time.time(), action='thin-completed', freed_bytes=freed)) + '\n')
        result = f'{freed / GIB:.1f} GiB freed according to df' if freed is not None else 'freed space unknown (df failed)'
        print(f'Time Machine: automatic thinning completed; {result}. Logged in snapshot-actions.jsonl.', flush=True)


def main():
    if run('uname', '-s').strip() != b'Darwin':
        return
    if '--periodic' not in sys.argv:
        inspect()
        return
    # Consent belongs to the user, so the lock and attempt history must too.
    # Changing install roots must not grant another attempt on the same disk.
    base = Path.home() / '.megavibe'
    base.mkdir(parents=True, exist_ok=True)
    with (base / 'snapshot-check.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        path = base / 'snapshot-state.json'
        try:
            state = load_state(path)
            # Retain attempts made by an older version in a custom install root.
            legacy = Path(os.environ.get('MEGAVIBE_HOME', str(base))) / path.name
            if legacy.resolve() != path.resolve():
                old = load_state(legacy)
                attempts = set(state.get('attempts', []))
                attempts.update(old.get('attempts', []))
                if old.get('attempt'):
                    attempts.add(old['attempt'])
                state['attempts'] = sorted(attempts)
        except (OSError, ValueError) as exc:
            # Do not reset or overwrite uncertain attempt history: that could
            # repeat an interrupted destructive action. Diagnostics remain useful.
            print(f'Time Machine: {exc}. Automatic thinning disabled; preserve this record and restore valid attempt history from a known-good copy before resuming. Read-only inspection follows.', flush=True)
            inspect()
            return
        inspect(True, state, path)


def load_state(path):
    try:
        # Path.exists() can suppress permission errors. Only a failed read with
        # ENOENT establishes absence; uncertain history must inhibit thinning.
        try:
            body = path.read_text()
        except FileNotFoundError:
            return {}
        state = json.loads(body)
        if not isinstance(state, dict):
            raise ValueError('expected an object')
        if 'level' in state and state['level'] not in ('OK', 'LOW', 'CRITICAL'):
            raise ValueError('invalid level')
        attempts = state.get('attempts', [])
        if not isinstance(attempts, list):
            raise ValueError('invalid attempts')
        if 'attempt' in state:
            attempts = attempts + [state['attempt']]
        if any(not isinstance(key, str) or not re.fullmatch(r'[0-9a-f]{64}', key) for key in attempts):
            raise ValueError('invalid attempt history')
        return state
    except (OSError, ValueError) as exc:
        raise ValueError(f'snapshot state unreadable at {path}: {exc}') from exc


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError):
        print('Time Machine snapshot inspection unavailable; retained bytes unknown.')
