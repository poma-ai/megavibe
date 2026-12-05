#!/usr/bin/env python3
"""Repository-volume allocation roots and identity-based footprint receipts."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys


def root(repo):
    repo = Path(repo).resolve()
    result = subprocess.run(['git', '-C', str(repo), 'worktree', 'list', '--porcelain', '-z'],
                            capture_output=True, timeout=5)
    primary = Path(os.fsdecode(result.stdout.split(b'\0')[0])[9:]).resolve() if result.returncode == 0 else repo
    if result.returncode == 0 and not (primary / '.git').exists():
        primary = Path(subprocess.check_output(['git', '-C', str(repo), 'rev-parse', '--show-toplevel'], timeout=5).decode().strip()).resolve()
    configured = os.environ.get('MEGAVIBE_PROJECT_VOLUME')
    base = Path(configured) if configured else primary.parent
    if not configured and base.stat().st_dev != primary.stat().st_dev:
        # The checkout itself can be a mount root: its parent is another disk.
        base = primary
    if not base.is_absolute() or not base.is_dir():
        raise ValueError('MEGAVIBE_PROJECT_VOLUME must name an existing absolute directory')
    base = base.resolve()
    key = hashlib.sha256(os.fsencode(primary)).hexdigest()[:16]
    dest = base / '.megavibe-work' / str(os.getuid()) / key
    if result.returncode == 0:
        checkout = Path(subprocess.check_output(['git', '-C', str(repo), 'rev-parse', '--show-toplevel'], timeout=5).decode().strip()).resolve()
        for tree in set((primary, checkout)):
            if tree not in dest.parents:
                continue
            relative = (base / '.megavibe-work').relative_to(tree).as_posix()
            # Gitignore metacharacters and spaces must match literally.
            pattern = '/' + ''.join('\\' + c if c in '\\*?[]#! ' else c for c in relative) + '/'
            exclude = Path(subprocess.check_output(['git', '-C', str(tree), 'rev-parse', '--git-path', 'info/exclude'], timeout=5).decode().strip())
            if not exclude.is_absolute():
                exclude = tree / exclude
            if exclude.is_symlink():
                raise ValueError('refusing to modify symlinked Git exclude file')
            content = exclude.read_text() if exclude.exists() else ''
            if pattern not in content.splitlines():
                exclude.parent.mkdir(parents=True, exist_ok=True)
                with exclude.open('a') as stream:
                    stream.write('\n' + pattern + '\n')
    # Do not silently follow a scratch root someone replaced with a symlink.
    for part in reversed([dest, *dest.parents]):
        if part.is_symlink():
            raise ValueError('storage root contains a symlink')
    dest.mkdir(parents=True, exist_ok=True, mode=0o700)
    if dest.stat().st_uid != os.getuid():
        raise ValueError('storage root has a different owner')
    return dest


def registry():
    return Path(os.environ.get('MEGAVIBE_HOME', str(Path.home() / '.megavibe'))) / 'storage.jsonl'


def register(path, session=None):
    path = Path(path).absolute()
    if path.is_symlink() or not path.is_dir():
        raise ValueError('only real directories can be registered')
    path = path.resolve()
    st = path.stat()
    row = dict(path=str(path), dev=st.st_dev, ino=st.st_ino,
               session=os.environ.get('CLAUDE_CODE_SESSION_ID', '') if session is None else session)
    ledger = registry()
    ledger.parent.mkdir(parents=True, exist_ok=True)
    with ledger.open('a+') as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        stream.seek(0, os.SEEK_END)
        if stream.tell():
            stream.seek(stream.tell() - 1)
            if stream.read(1) != '\n':
                stream.write('\n')  # isolate an interrupted last append
        stream.write(json.dumps(row) + '\n')


def paths(session=None, *, errors=None):
    strict = errors is None
    if strict:
        errors = []
    ledger = registry()
    # exists() suppresses access errors on newer Python versions. Only a failed
    # open with ENOENT proves absence; denied traversal/read access is unknown.
    try:
        stream = ledger.open('rb')
    except FileNotFoundError:
        return []
    except OSError as exc:
        raise ValueError(f'registry read incomplete: {exc}') from exc
    selected = set()
    latest = {}
    with stream:
        fcntl.flock(stream, fcntl.LOCK_SH)
        for number, line in enumerate(stream, 1):
            try:
                row = json.loads(line)
                if (not isinstance(row, dict) or not isinstance(row.get('path'), str)
                        or not Path(row['path']).is_absolute()
                        or not isinstance(row.get('session'), str)
                        or type(row.get('dev')) is not int or type(row.get('ino')) is not int):
                    raise ValueError('invalid record')
                latest[row['path']] = row
            except (ValueError, UnicodeError):
                errors.append(f'line {number}: invalid or incomplete record')
    for row in latest.values():
        path = Path(row['path'])
        if session is not None and row['session'] != session:
            continue
        try:
            st = path.lstat()
            if not path.is_symlink() and path.is_dir() and (st.st_dev, st.st_ino) == (row['dev'], row['ino']):
                selected.add(path)
        except FileNotFoundError:
            pass
        except OSError:
            errors.append('registered directory identity could not be checked')
    if strict and errors:
        raise ValueError('registry read incomplete: ' + '; '.join(errors[:5]))
    return sorted(selected)


if __name__ == '__main__':
    try:
        mode = sys.argv[1]
        if mode == 'root':
            print(root(sys.argv[2] if len(sys.argv) > 2 else '.'))
        elif mode == 'attach-session':
            current = Path.cwd().resolve()
            for path in paths():
                if current == path or path in current.parents:
                    register(path, sys.argv[2])
        elif mode == 'worktree-root':
            repo = Path(sys.argv[2]).resolve()
            if os.environ.get('MEGAVIBE_PROJECT_VOLUME') or repo.stat().st_dev != repo.parent.stat().st_dev:
                print(root(repo) / 'worktrees')
            else:
                print(repo.parent)
        elif mode == 'register':
            register(sys.argv[2])
        elif mode == 'paths':
            errors = []
            for path in paths(sys.argv[2] if len(sys.argv) > 2 else None, errors=errors):
                if '\n' in str(path) or '\t' in str(path):
                    raise ValueError('path cannot be represented in shell footprint report')
                print(path)
            if errors:
                raise ValueError('registry read incomplete: ' + '; '.join(errors[:5]))
        elif mode == 'check-location':
            expected = root(sys.argv[2])
            actual = Path(sys.argv[3]).absolute()
            while not actual.exists():
                actual = actual.parent
            if actual.stat().st_dev != expected.stat().st_dev:
                raise ValueError(f'output must be on the repository/configured volume; use {expected}')
        else:
            raise ValueError('expected root, register, paths or check-location')
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'project storage: {exc}', file=sys.stderr)
        sys.exit(2)
