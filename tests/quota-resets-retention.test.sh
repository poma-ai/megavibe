#!/usr/bin/env bash
# Large synthetic ledgers must remain usable without losing user decisions.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/quota-retention.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_QUOTA_DIR="$T/ledger"
export MEGAVIBE_NOW=1800000000 MEGAVIBE_USAGE_FILE="$T/no-usage" MEGAVIBE_CODEX_HOME="$T/no-codex"
mkdir -p "$HOME" "$T/bin"
export QUOTA_TRIPWIRE="$T/called"
for cli in codex claude curl wget; do
  printf '#!/bin/sh\necho called >> "$QUOTA_TRIPWIRE"\nexit 99\n' > "$T/bin/$cli"
  chmod +x "$T/bin/$cli"
done
export PATH="$T/bin:$PATH"
qr() { bash "$REPO/scripts/quota-resets.sh" "$@"; }
PASS=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else printf 'FAIL: %s\n' "$1"; exit 1; fi; }
python3 - "$REPO" <<'PY'
import importlib.util, os
from pathlib import Path
import sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('qr', Path(sys.argv[1]) / 'scripts/quota-resets.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
root = Path(os.environ['MEGAVIBE_QUOTA_DIR'])
root.mkdir()
# Dense observations across a full week, ending in an exhausted window.
q.save(root, [q.record('observation', provider='codex', window='weekly',
    observed_at=1800000000 - i * 20, resets_at=1800010000, used_percent=100)
    for i in range(25000)])
PY
check 'add at old observation cap succeeds' 'qr add codex cap-credit 1800001800'
check 'due still works after crossing old cap' 'qr due | grep -Eq cap-credit'
check 'list remains readable' 'qr list | jq -e ".credits | length == 1" >/dev/null'
qr add codex dismissed 1800020000
qr done dismissed
qr done cap-credit
qr add codex pressure 1800020000
check 'retained latest still triggers pressure' 'qr due | grep -Eq "pressure.*window exhausted"'
# A peer may reintroduce old observations, even beyond the former load cap.
python3 - "$REPO" <<'PY'
import importlib.util, os, sys
from pathlib import Path
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('qr', Path(sys.argv[1]) / 'scripts/quota-resets.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
root = Path(os.environ['MEGAVIBE_QUOTA_DIR'])
q.save(root, [q.record('observation', provider='claude', window='weekly',
    observed_at=1799000000 - i * 20, resets_at=1800010000, used_percent=20)
    for i in range(25001)])
PY
check 'oversized peer merge readable before compaction' 'qr list >/dev/null'
check 'peek preserves ledger and deduplication' 'before=$(find "$MEGAVIBE_QUOTA_DIR" -name "*.json" | wc -l); [ -z "$(qr due --peek)" ] && [ "$before" = "$(find "$MEGAVIBE_QUOTA_DIR" -name "*.json" | wc -l)" ]'
qr observe
check 'observations bounded after mutation' '[ "$(find "$MEGAVIBE_QUOTA_DIR" -name "*.json" | wc -l)" -lt 3000 ]'
check 'credits dismissals and receipts survive pruning' 'qr list | jq -e "(.credits | length == 3) and (.credits[] | select(.id == \"dismissed\") | .status == \"done\") and (.credits[] | select(.id == \"cap-credit\") | .reminded == [\"expiry\", \"pressure\"]) and (.credits[] | select(.id == \"pressure\") | .reminded == [\"pressure\"])" >/dev/null'
check 'pruning does not repeat notices' '[ -z "$(qr due)" ]'
# Dense samples in all four scopes: saved history alone must still forecast.
export MEGAVIBE_QUOTA_DIR="$T/pace-ledger"
python3 - "$REPO" <<'PYFIX'
import importlib.util, os, sys
from pathlib import Path
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('qr', Path(sys.argv[1]) / 'scripts/quota-resets.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
root = Path(os.environ['MEGAVIBE_QUOTA_DIR'])
root.mkdir()
q.save(root, [q.record('observation', provider=p, window=w,
    observed_at=1800000000 - i * 20, resets_at=1800010000,
    used_percent=99 - i * 20 / 1800)
    for p in q.PROVIDERS for w in q.WINDOWS for i in range(1200)])
PYFIX
qr observe
check 'all four scopes have bounded history' '[ "$(find "$MEGAVIBE_QUOTA_DIR" -name "*.json" | wc -l)" -le 2892 ]'
check 'latest point in every scope preserved' 'qr list | jq -e ".windows | all(.latest.used_percent == 99 and .latest.observed_at == 1800000000)" >/dev/null'
for provider in claude codex; do
  for window in weekly five-hour; do
    qr add "$provider" "$provider-$window" 1800020000 --window "$window"
  done
done
qr due > "$T/pace-due"
check 'retained history forecasts without source logs' '[ "$(grep -Ec "estimated to exhaust" "$T/pace-due")" = 4 ]'
check 'repeat compaction preserves forecast receipts' '[ -z "$(qr due)" ]'
check 'no provider or network calls' '[ ! -e "$QUOTA_TRIPWIRE" ]'
printf 'quota-resets-retention: %s passed, 0 failed\n' "$PASS"
