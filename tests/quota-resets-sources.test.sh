#!/usr/bin/env bash
# Optional source I/O failures must not suppress saved credit reminders.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/quota-sources.XXXXXX")
trap 'chmod -R u+rwX "$T"; rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW=1800000000
export MEGAVIBE_USAGE_FILE="$T/claude.jsonl" MEGAVIBE_CODEX_HOME="$T/codex"
export MEGAVIBE_QUOTA_DIR="$T/ledger" QUOTA_TRIPWIRE="$T/called"
mkdir -p "$HOME" "$T/bin" "$MEGAVIBE_CODEX_HOME/sessions"
for cli in codex claude curl wget; do
  printf '#!/bin/sh\necho called >> "$QUOTA_TRIPWIRE"\nexit 99\n' > "$T/bin/$cli"
  chmod +x "$T/bin/$cli"
done
export PATH="$T/bin:$PATH"
qr() { bash "$REPO/scripts/quota-resets.sh" "$@"; }

# Reproduce the reported permission failure through the real CLI.
qr add codex credit-1 1800001800
printf '{}\n' > "$MEGAVIBE_USAGE_FILE"
chmod 000 "$MEGAVIBE_USAGE_FILE"
qr due > "$T/due" 2> "$T/err"
grep -Eq 'credit-1.*expires within 60 minutes' "$T/due"
chmod 600 "$MEGAVIBE_USAGE_FILE"

# Inject I/O failures too: this exercises permissions even when run as root,
# plus files disappearing during discovery and unavailable session directories.
python3 - "$REPO" <<'PY'
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('qr', Path(sys.argv[1]) / 'scripts/quota-resets.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
root = Path(os.environ['MEGAVIBE_QUOTA_DIR'])
claude = Path(os.environ['MEGAVIBE_USAGE_FILE'])
sessions = Path(os.environ['MEGAVIBE_CODEX_HOME']) / 'sessions'
broken = sessions / 'rollout-unreadable.jsonl'
healthy = sessions / 'rollout-healthy.jsonl'
claude.write_text(json.dumps(dict(t=1800000000, sd=dict(p=100, r=1800010000))) + '\n')
row = json.dumps(dict(timestamp='2027-01-15T08:00:00Z', payload=dict(rate_limits=dict(
    primary=dict(window_minutes=10080, used_percent=100, resets_at=1800010000))))) + '\n'
broken.write_text(row)
healthy.write_text(row)

def run(*args):
    out = io.StringIO()
    with patch.object(sys, 'argv', ['quota-resets', *args]), contextlib.redirect_stdout(out):
        q.main()
    return out.getvalue()

cases = [('open', claude), ('open', broken), ('stat', broken), ('glob', sessions)]
for i, (method, target) in enumerate(cases):
    os.environ['MEGAVIBE_QUOTA_DIR'] = str(root.parent / f'failure-{i}')
    provider = 'claude' if target == sessions else 'codex'
    run('add', 'codex' if provider == 'claude' else 'claude', 'expiry', '1800001800')
    run('add', provider, 'pressure', '1800020000')
    original = getattr(Path, method)

    def fail_source(path, *args, **kwargs):
        if path == target:
            if method == 'stat':
                raise FileNotFoundError('private-source-detail')
            raise PermissionError('private-source-detail')
        return original(path, *args, **kwargs)

    err = io.StringIO()
    with patch.object(Path, method, fail_source), contextlib.redirect_stderr(err):
        for _ in range(2):
            text = run('due', '--peek')
            assert 'expiry expires within 60 minutes' in text, method
            assert 'pressure may be needed' in text, 'healthy source lost'
        text = run('due')
        assert 'expiry expires within 60 minutes' in text
        assert run('due') == '', 'receipt lost during source failure'
    assert 'private-source-detail' not in err.getvalue(), 'source detail leaked'
    assert run('due') == '', 'recovered source repeated reminder'

# Ledger access failures remain fatal even with an expiry due.
os.environ['MEGAVIBE_QUOTA_DIR'] = str(root.parent / 'strict-ledger')
run('add', 'codex', 'expiry', '1800001800')
ledger_file = next(Path(os.environ['MEGAVIBE_QUOTA_DIR']).glob('*.json'))
original = Path.open
def fail_ledger(path, *args, **kwargs):
    if path == ledger_file:
        raise PermissionError('private-ledger-detail')
    return original(path, *args, **kwargs)
with patch.object(Path, 'open', fail_ledger):
    try:
        run('due')
    except PermissionError:
        pass
    else:
        raise AssertionError('unreadable ledger accepted')
print('quota-resets-sources: 6 scenarios passed, 0 failed')
PY
[ ! -e "$QUOTA_TRIPWIRE" ]
