#!/usr/bin/env bash
# Storage failures must not acknowledge reminders that never reached stdout.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/quota-storage.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW=1800000000
export MEGAVIBE_USAGE_FILE="$T/claude.jsonl" MEGAVIBE_CODEX_HOME="$T/no-codex"
export MEGAVIBE_QUOTA_DIR="$T/ledger" QUOTA_TRIPWIRE="$T/called"
mkdir -p "$HOME" "$T/bin"
for cli in codex claude curl wget; do
  printf '#!/bin/sh\necho called >> "$QUOTA_TRIPWIRE"\nexit 99\n' > "$T/bin/$cli"
  chmod +x "$T/bin/$cli"
done
export PATH="$T/bin:$PATH"
python3 - "$REPO" <<'PY'
import contextlib
import errno
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('qr', Path(sys.argv[1]) / 'scripts/quota-resets.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
base = Path(os.environ['MEGAVIBE_QUOTA_DIR'])
source = Path(os.environ['MEGAVIBE_USAGE_FILE'])


def run(*args, out=None):
    out = out if out is not None else io.StringIO()
    with patch.object(sys, 'argv', ['quota-resets', *args]), contextlib.redirect_stdout(out):
        q.main()
    return out.getvalue()


class StorageFailures(unittest.TestCase):
    def test_failures(self):
        cases = ('observation', 'prune', 'first-receipt', 'second-receipt',
                 'dual-receipt', 'stdout-flush')
        for case in cases:
            with self.subTest(case=case):
                root = base / case
                os.environ['MEGAVIBE_QUOTA_DIR'] = str(root)
                # The observation failure matches the reported reproduction.
                source.write_text('{"t":1800000000,"sd":{"p":20,"r":1800010000}}\n')
                provider = 'claude' if case == 'dual-receipt' else 'codex'
                run('add', provider, 'credit-1', '1800001800')
                if case == 'second-receipt':
                    run('add', 'codex', 'credit-2', '1800001801')
                if case == 'dual-receipt':
                    source.write_text('{"t":1800000000,"sd":{"p":100,"r":1800010000}}\n')
                if case == 'prune':
                    q.save(root, [q.record('observation', provider='claude', window='weekly',
                        observed_at=1799900000, resets_at=1799990000, used_percent=10)])

                original_replace, original_unlink = os.replace, Path.unlink
                published = []

                def fail_publish(src, dst):
                    row = json.loads(Path(src).read_text())
                    if row['kind'] == 'observation' and case == 'observation':
                        raise OSError(errno.ENOSPC, 'injected storage failure')
                    if row['kind'] == 'receipt':
                        nth = 1 if case == 'first-receipt' else 2
                        if case in ('first-receipt', 'second-receipt', 'dual-receipt') and len(published) + 1 == nth:
                            raise OSError(errno.ENOSPC, 'injected storage failure')
                    original_replace(src, dst)
                    if row['kind'] == 'receipt':
                        published.append(row)

                def fail_prune(path, *args, **kwargs):
                    if case == 'prune' and path.suffix == '.json':
                        raise PermissionError('injected pruning failure')
                    return original_unlink(path, *args, **kwargs)

                class FailedFlush(io.StringIO):
                    def flush(self):
                        raise BrokenPipeError('injected stdout failure')

                out = FailedFlush() if case == 'stdout-flush' else io.StringIO()
                with patch.object(os, 'replace', fail_publish), patch.object(Path, 'unlink', fail_prune), patch.object(q, 'notify') as notify:
                    with self.assertRaises(OSError):
                        run('due', '--notify', out=out)
                    saved = [r for r in q.load(root) if r['kind'] == 'receipt']
                    if case in ('observation', 'prune', 'stdout-flush'):
                        self.assertEqual(saved, [], 'undelivered reminder acknowledged')
                        notify.assert_not_called()
                        if case != 'stdout-flush':
                            self.assertEqual(out.getvalue(), '')
                    else:
                        self.assertIn('credit-1 expires within 60 minutes', out.getvalue())
                        if case == 'second-receipt':
                            self.assertIn('credit-2 expires within 60 minutes', out.getvalue())
                        self.assertEqual(len(saved), 0 if case == 'first-receipt' else 1)
                        notify.assert_called_once()
                retry = run('due')
                if case in ('observation', 'prune', 'stdout-flush', 'first-receipt'):
                    self.assertIn('credit-1 expires within 60 minutes', retry)
                elif case == 'second-receipt':
                    self.assertIn('credit-2 expires within 60 minutes', retry)
                # All partial receipts belong to notices already emitted; retries settle.
                self.assertEqual(run('due'), '')


suite = unittest.defaultTestLoader.loadTestsFromTestCase(StorageFailures)
result = unittest.TextTestRunner().run(suite)
if not result.wasSuccessful():
    sys.exit(1)
print('quota-resets-storage: 6 scenarios passed, 0 failed')
PY
[ ! -e "$QUOTA_TRIPWIRE" ]
