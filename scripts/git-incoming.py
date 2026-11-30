#!/usr/bin/env python3
"""Report Git quarantine leftovers. Cleanup is explicit and ownership-gated.

before/failed surround Megavibe's own push and latch automatic retries.
Cleanup requires exact --created-by-me PATH arguments: an explicit assertion by
the caller, not inferred ownership. Unknown provenance requires the user's
confirmation under the existing deletion rules. Never empty the Trash.
"""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
from urllib.parse import unquote, urlsplit


def git(repo, *args):
    return subprocess.check_output(['git', '-C', str(repo), *args], stderr=subprocess.DEVNULL, timeout=3).decode().strip()


def targets(repo):
    common = Path(git(repo, 'rev-parse', '--git-common-dir'))
    if not common.is_absolute():
        common = Path(repo) / common
    result = [common.resolve()]
    base = Path(repo)
    if git(repo, 'rev-parse', '--is-bare-repository') != 'true':
        base = Path(git(repo, 'rev-parse', '--show-toplevel'))
    # Only local filesystem remotes: never interpret an SSH URL as a path.
    for name in git(repo, 'remote').splitlines():
        url = git(repo, 'remote', 'get-url', '--push', name)
        if url.startswith('file://'):
            parsed = urlsplit(url)
            if parsed.netloc not in ('', 'localhost') or parsed.query or parsed.fragment:
                continue
            path = Path(unquote(parsed.path))
            if not path.is_absolute():
                continue
        else:
            if ':' in url or not url:
                continue
            path = Path(url)
        if not path.is_absolute():
            path = base / path
        # is_dir() can suppress access errors and silently hide a local remote.
        # Only absent paths are skippable; other failures make inspection incomplete.
        try:
            info = path.stat()
        except (FileNotFoundError, NotADirectoryError):
            continue
        if stat.S_ISDIR(info.st_mode) and git(path, 'rev-parse', '--is-bare-repository') == 'true':
            result.append(path.resolve())
    return list(dict.fromkeys(result))


def entries(repo):
    result = {}
    for target in targets(repo):
        # glob() suppresses enumeration errors, making an unreadable object
        # store look empty. Enumerate and stat explicitly so errors reach the
        # incomplete-inspection diagnostic and prevent any cleanup.
        for path in (target / 'objects').iterdir():
            if not path.name.startswith('tmp_objdir-incoming-'):
                continue
            st = path.lstat()
            if stat.S_ISDIR(st.st_mode):
                result[str(path)] = [st.st_dev, st.st_ino]
    return result


def state(repo):
    return targets(repo)[0] / 'megavibe-push-state.json'


def read(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {}


def save(path, data):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(data))
    temp.replace(path)


def idle():
    # Deliberately global: an unrelated Git process can delay cleanup, never
    # make cleanup less safe. An unavailable process/open-file scan keeps data.
    ps = subprocess.check_output(['ps', '-axo', 'comm='], timeout=3).decode()
    return not any(re.match(r'git(?:$|[- ])', Path(line.strip()).name) for line in ps.splitlines())


def main(mode, repo, claims=()):
    repo = Path(repo).resolve()
    record = state(repo)
    data = read(record)
    if mode == 'before':
        data['before'] = entries(repo)
        data['failed'] = time.time()  # interrupted pushes also stop automatic retries
        save(record, data)
    elif mode == 'failed':
        before = data.pop('before', {})
        data['failed'] = time.time()
        data['incoming'] = {p: identity for p, identity in entries(repo).items() if p not in before}
        save(record, data)
    elif mode == 'success':
        save(record, {})
    elif mode == 'blocked':
        if data.get('failed'):
            print('auto-push paused after failure; inspect git-incoming.py report, then run a manual git push successfully before retrying.')
            return 1
    elif mode in ('report', 'trash'):
        if data.get('failed'):
            print(f'git: auto-push failed in {str(repo)!r}; automatic retries paused.', flush=True)
        candidates = entries(repo)
        selected = set()
        if mode == 'trash':
            if not claims or len(claims) % 2 or any(claims[i] != '--created-by-me' for i in range(0, len(claims), 2)):
                raise ValueError('trash requires exact --created-by-me PATH arguments; unknown ownership needs user confirmation')
            if any(Path(claims[i]).is_symlink() for i in range(1, len(claims), 2)):
                raise ValueError('refusing a symlink target')
            selected = {str(Path(claims[i]).resolve(strict=True)) for i in range(1, len(claims), 2)}
            if not selected <= candidates.keys():
                raise ValueError('every named path must be a real incoming directory in this repository')
        # One bounded du for the whole set, not one timeout per directory.
        sizes = {}
        if candidates:
            measured = subprocess.check_output(['du', '-sk', *candidates], timeout=3).decode()
            for row in measured.splitlines():
                kb, _, name = row.partition('\t')
                sizes[name] = int(kb)
            if set(sizes) != set(candidates):
                raise ValueError('incoming size report incomplete')
            print(f'git incoming: {len(candidates)} directories, {sum(sizes.values()) / 1048576:.2f} GiB total in {str(repo)!r}; inspect git-incoming.py report for paths.', flush=True)
        for index, (name, identity) in enumerate(candidates.items()):
            path = Path(name)
            if index < 5 or name in selected:
                print(f'  {sizes[name] / 1048576:.2f} GiB at {name!r} (temporary; verify provenance before Trash move)', flush=True)
            if mode == 'trash':
                if name not in selected:
                    print('kept: not explicitly attributed and selected')
                    continue
                if time.time() - path.stat().st_mtime < 3600 or not idle():
                    print('kept: recent or Git is running')
                    continue
                scan = subprocess.run(['lsof', '-t', '+D', str(path.parent.parent)],
                                      capture_output=True, timeout=5)
                if scan.returncode != 1 or scan.stdout or scan.stderr:
                    print('kept: repository is open or idle state is unknown')
                    continue
                if list((path.parent.parent).glob('**/*.lock')) or path.is_symlink() or [path.stat().st_dev, path.stat().st_ino] != identity:
                    print('kept: repository lock or identity changed')
                    continue
                subprocess.run([str(Path(__file__).with_name('trash.sh')), '-r', '--', str(path)], check=True, timeout=30)
    else:
        raise ValueError('expected report, trash, before, failed, success or blocked')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else '.', sys.argv[3:]))
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'git incoming: inspection incomplete: {exc}', file=sys.stderr)
        sys.exit(2)
