#!/usr/bin/env python3
"""Bound auto-commit input before staging; also usable as a pre-commit hook.

worktree checks every eligible file before `git add -A`; staged checks the actual
index blobs changed from HEAD. Limits are MiB, positive integers. deliverables
only warns about tracked output; ignore-deliverables ensures the ignore rule.
"""
import collections
import os
from pathlib import Path
import stat
import subprocess
import sys


def git(repo, *args, data=None):
    return subprocess.check_output(['git', '-C', str(repo), *args], input=data,
                                   stderr=subprocess.PIPE, timeout=30)


def limit(name, default):
    value = int(os.environ.get(name, default))
    if not 0 < value < 1000000:
        raise ValueError(name + ' must be a positive MiB value')
    return value * 1024 * 1024


def warn_tracked_deliverables(root):
    try:
        tracked = git(root, 'ls-files', '-z', '--', 'megavibe-deliverables')
    except (OSError, subprocess.SubprocessError) as exc:
        # This advisory must not hide a broken index as an empty tracked set.
        # The worktree/staged guards still enforce their own Git checks.
        print(f'git size guard: WARNING: cannot inspect tracked deliverables: {exc}', file=sys.stderr)
        return
    if tracked:
        print('WARNING: megavibe-deliverables/ has already tracked files; .gitignore does not '
              'stop their changes entering automatic commits. Megavibe will not untrack them automatically. '
              'To stop tracking them, review and run git rm -r --cached -- megavibe-deliverables '
              'in this repository, then commit the index change; working files stay on disk.',
              file=sys.stderr)


def check(repo, mode):
    file_cap = limit('MEGAVIBE_GIT_MAX_FILE_MB', 50)
    dir_cap = limit('MEGAVIBE_GIT_MAX_DIR_MB', 500)
    root = Path(os.fsdecode(git(repo, 'rev-parse', '--show-toplevel')).strip())
    if mode in ('ignore-deliverables', 'worktree', 'staged', 'deliverables'):
        warn_tracked_deliverables(root)
    if mode == 'deliverables':
        return
    if mode == 'ignore-deliverables':
        ignore = root / '.gitignore'
        if ignore.is_symlink():
            raise ValueError('refusing to change a symlinked .gitignore')
        probe = subprocess.run(['git', '-C', str(root), 'check-ignore', '-q', '--no-index', 'megavibe-deliverables'], timeout=5)
        if probe.returncode == 1:
            with ignore.open('a') as stream:
                stream.write('\n/megavibe-deliverables\n')
        elif probe.returncode:
            raise ValueError('cannot verify deliverables ignore rule')
        return
    sizes = {}
    if mode == 'worktree':
        names = git(root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard')
        for raw in set(names.split(b'\0')) - {b''}:
            path = root / os.fsdecode(raw)
            try:
                info = path.lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode):
                sizes[os.fsdecode(raw)] = info.st_size
        # File cap covers every candidate; directory cap covers changed candidates.
        changed = set(git(root, 'ls-files', '-z', '--modified', '--others', '--exclude-standard').split(b'\0'))
        changed.update(git(root, 'diff', '--cached', '--name-only', '-z', '--diff-filter=ACMRT').split(b'\0'))
    elif mode == 'outgoing':
        objects = git(root, 'rev-list', '--objects', '@{u}..HEAD').splitlines()
        if objects:
            rows = git(root, 'cat-file', '--batch-check=%(objecttype) %(objectsize)',
                       data=b'\n'.join(row.split(b' ', 1)[0] for row in objects) + b'\n').splitlines()
            for obj, row in zip(objects, rows):
                kind, size = row.split()
                if kind == b'blob' and int(size) > file_cap:
                    raise ValueError(f'outgoing blob {os.fsdecode(obj)!r} exceeds file limit; repair unpublished history before pushing')
        return
    elif mode == 'staged':
        changed = set(git(root, 'diff', '--cached', '--name-only', '-z', '--diff-filter=ACMRT').split(b'\0'))
        entries = git(root, 'ls-files', '--stage', '-z').split(b'\0')
        blobs = []
        for entry in entries:
            if not entry:
                continue
            meta, name = entry.split(b'\t', 1)
            perm, oid, stage = meta.split()
            if name in changed and perm != b'160000':
                if stage != b'0':
                    raise ValueError('unmerged index')
                blobs.append((name, oid))
        if blobs:
            rows = git(root, 'cat-file', '--batch-check=%(objectsize)',
                       data=b'\n'.join(oid for _, oid in blobs) + b'\n').splitlines()
            sizes = {os.fsdecode(name): int(size) for (name, _), size in zip(blobs, rows)}
    else:
        raise ValueError('expected worktree or staged')
    problems = [f'{name!r}: {size / 1048576:.1f} MiB exceeds file limit {file_cap / 1048576:g} MiB'
                for name, size in sizes.items() if size > file_cap]
    totals = collections.Counter()
    for name, size in sizes.items():
        if os.fsencode(name) not in changed:
            continue
        for parent in Path(name).parents:
            totals[str(parent)] += size
    problems.extend(f'{name!r}: {size / 1048576:.1f} MiB of changed files exceeds directory limit {dir_cap / 1048576:g} MiB'
                    for name, size in totals.items() if size > dir_cap)
    if problems:
        raise ValueError('commit size guard refused:\n' + '\n'.join(problems[:20]) +
                         '\nKeep large output outside git or explicitly configure MEGAVIBE_GIT_MAX_FILE_MB / MEGAVIBE_GIT_MAX_DIR_MB.')


if __name__ == '__main__':
    try:
        check(sys.argv[2] if len(sys.argv) > 2 else '.', sys.argv[1] if len(sys.argv) > 1 else 'staged')
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'git size guard: {exc}', file=sys.stderr)
        sys.exit(1)
