#!/bin/bash
# /bin/bash tests/disk-growth.test.sh
# The growth log (scripts/disk-growth.py, reached as `disk-watch.sh growth`): `record` writes one
# free-space row (its own rate limit), `scan` measures every watched directory once (a timed-out du is a
# gap and never a zero, a du with unreadable parts is a lower bound), `report` shows the trend, the largest
# directories and growth between complete scans; plus a torn or non-UTF-8 log, rotation, the default path
# list and the hook wiring. Everything runs against temp directories; nothing outside them is read.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-growth.XXXXXX") || exit 2
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }

export MEGAVIBE_DISK_GROWTH_DIR="$T/log"
export MEGAVIBE_DISK_GROWTH_PATHS="$T/a:$T/b"
mkdir -p "$T/a" "$T/b"
head -c 102400 /dev/zero > "$T/a/f"
head -c 102400 /dev/zero > "$T/b/f"
G="python3 $REPO/scripts/disk-growth.py"
LOG="$T/log/log.jsonl"
rows() { grep -c . "$LOG" 2>/dev/null || echo 0; }

check "report with no log says no samples" '[[ "$($G report)" == *"no samples yet"* ]]'
check "bad hours is a usage error" '! $G report abc 2>/dev/null'
check "unknown command is a usage error" '! $G nope 2>/dev/null'
check "paths lists the override" '[ "$($G paths)" = "$T/a
$T/b" ]'

# record: free space only, never a directory, rate limited
$G record --force; $G record --force
check "two forced samples, two rows" '[ "$(rows)" = 2 ]'
check "record writes no directory" '[ "$(jq -s "map(select(has(\"path\"))) | length" "$LOG")" = 0 ]'
check "each row has free space" '[ "$(jq -s "map(select(.free_kb > 0)) | length" "$LOG")" = 2 ]'
before=$(rows); $G record
check "unforced call inside the interval adds nothing" '[ "$(rows)" = "$before" ]'
MEGAVIBE_DISK_GROWTH_MINS=0 $G record
check "MINS=0 switches recording off" '[ "$(rows)" = "$before" ]'
n=$(rows); MEGAVIBE_DISK_PATH="$T" $G record --force
check "MEGAVIBE_DISK_PATH selects the measured volume" '[ "$(rows)" = $((n + 1)) ]'

# scan: every watched directory once, sizes shown, row per directory
: > "$LOG"
out=$($G scan)
check "scan writes one row per directory" '[ "$(rows)" = 2 ] && [ "$(jq -r .path "$LOG" | paste -sd, -)" = "$T/a,$T/b" ]'
check "scan rows carry a size and free space" '[ "$(jq -s "map(select(.kb > 0 and .free_kb > 0)) | length" "$LOG")" = 2 ]'
check "scan prints the sizes" '[[ "$out" == *"$T/a"* && "$out" == *"MB"* ]]'
check "scan is not blocked by the record rate limit and record is not blocked by scan rows" '$G record; [ "$(rows)" = 3 ]'

# growth between two scans: the grown directory shows its delta, the unchanged one is not reported as grown
head -c 3145728 /dev/zero > "$T/a/big"
$G scan >/dev/null
python3 - "$LOG" <<'PYEOF'
import json, sys
p = sys.argv[1]
rows = [json.loads(l) for l in open(p)]
for r in rows[:3]:
    r["t"] -= 3600   # the first scan is an hour older than the second
open(p, "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
rep=$($G report 24)
check "report shows the grown directory with its delta" 'echo "$rep" | grep -Eq "\+3\.[0-9] MB .*/a "'
check "report lists the largest directories" '[[ "$rep" == *"largest watched directories"* ]]'
check "the header counts free-space rows, not directory rows" 'echo "$rep" | grep -q "^disk growth: 1 free-space sample"'

# a timed-out du is a gap, not a zero, and does not break the scan
mkdir -p "$T/bin"; printf '#!/bin/bash\nsleep 5\n' > "$T/bin/du"; chmod +x "$T/bin/du"
: > "$LOG"
PATH="$T/bin:$PATH" MEGAVIBE_DISK_GROWTH_DU_SECS=1 $G scan >/dev/null
check "timed-out du still logs a row per directory" '[ "$(rows)" = 2 ]'
check "the gap has kb null, not 0" '[ "$(tail -1 "$LOG" | jq -c ".kb")" = null ]'
check "report lists the gap" '$G report 24 | grep -q "timed out or unreadable"'
rm -f "$T/bin/du"

# the whole-scan deadline is enforced, not only checked before each directory
: > "$LOG"
printf '#!/bin/bash\nsleep 5\n' > "$T/bin/du"; chmod +x "$T/bin/du"
SECONDS=0; PATH="$T/bin:$PATH" MEGAVIBE_DISK_GROWTH_DU_SECS=2 MEGAVIBE_DISK_GROWTH_SCAN_SECS=3 $G scan >/dev/null; el=$SECONDS
check "two slow directories finish within the scan limit" '[ "$el" -le 4 ]'
check "a total limit below the per-directory limit wins" 'SECONDS=0; PATH="$T/bin:$PATH" MEGAVIBE_DISK_GROWTH_DU_SECS=4 MEGAVIBE_DISK_GROWTH_SCAN_SECS=1 $G scan >/dev/null; [ $SECONDS -le 3 ]'
rm -f "$T/bin/du"

# the scan limit skips what it cannot reach in time and says so
: > "$LOG"
printf '#!/bin/bash\nsleep 2\n' > "$T/bin/du"; chmod +x "$T/bin/du"
sl=$(PATH="$T/bin:$PATH" MEGAVIBE_DISK_GROWTH_DU_SECS=1 MEGAVIBE_DISK_GROWTH_SCAN_SECS=1 $G scan)
check "scan limit reports skipped directories" '[[ "$sl" == *"not started before the 1 s scan limit"* ]]'
rm -f "$T/bin/du"

# a symlinked watched directory is followed, not logged as 0
ln -s "$T/a" "$T/link"
: > "$LOG"; MEGAVIBE_DISK_GROWTH_PATHS="$T/link" $G scan >/dev/null
check "symlinked directory reports its target size" '[ "$(tail -1 "$LOG" | jq .kb)" -gt 100 ]'

# a relative watched path is resolved, so two working directories are not one directory
mkdir -p "$T/w1/cache" "$T/w2/cache"; head -c 4194304 /dev/zero > "$T/w2/cache/f"
: > "$LOG"
(cd "$T/w1" && MEGAVIBE_DISK_GROWTH_PATHS=cache $G scan >/dev/null); (cd "$T/w2" && MEGAVIBE_DISK_GROWTH_PATHS=cache $G scan >/dev/null)
check "relative path is logged absolute and kept apart per directory" '[ "$(jq -r .path "$LOG" | paste -sd, -)" = "$T/w1/cache,$T/w2/cache" ]'
check "no growth is invented between two unrelated directories" '[[ "$($G report 1)" != *"+4.0 MB"* ]]'

# a changed MEGAVIBE_DISK_PATH never mixes two volumes in one trend
: > "$LOG"; $G record --force; MEGAVIBE_DISK_PATH=/dev $G record --force
python3 - "$LOG" <<'PYEOF'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
rows[0]["free_kb"] = 50000000   # the first volume had far more room than /dev: a mixed trend would show a drop
rows[0]["t"] -= 600
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
rep=$($G report 1)
check "samples of another volume are left out of the trend" '[[ "$rep" == *"another volume left out"* ]] && [[ "$rep" != *"biggest drops"* ]]'
n=$(rows); MEGAVIBE_DISK_PATH=/dev $G record
check "the rate limit is per volume" '[ "$(rows)" = "$n" ]; MEGAVIBE_DISK_PATH="$T" $G record --force; [ "$(rows)" = $((n + 1)) ]'

# one complete plus partial readings are not comparable
python3 - "$LOG" <<'PYEOF'
import json, sys, time
n = int(time.time())
rows = [{"t": n - 600, "free_kb": 9000000, "vol": "/x", "tot": 1, "path": "/x/mix", "kb": 1000},
        {"t": n - 300, "free_kb": 9000000, "vol": "/x", "tot": 1, "path": "/x/mix", "kb": 500, "partial": True}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
check "one complete and one partial reading are not compared" '[[ "$($G report 1)" == *"growth not computed"*"/x/mix"* ]]'

# the same path re-pointed at another filesystem is another volume
python3 - "$LOG" <<'PYEOF'
import json, sys, time
n = int(time.time())
rows = [{"t": n - 900, "free_kb": 50000000, "vol": "/v", "tot": 1},
        {"t": n - 600, "free_kb": 9000000, "vol": "/v", "tot": 2},
        {"t": n - 300, "free_kb": 8900000, "vol": "/v", "tot": 2}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
rep=$($G report 1)
check "a changed filesystem under an unchanged path is not a drop" '[[ "$rep" == *"another volume left out"* && "$rep" != *"biggest drops"* ]]'

# two rows in the same second keep their order: a newer incomplete reading is still flagged
python3 - "$LOG" <<'PYEOF'
import json, sys, time
n = int(time.time())
rows = [{"t": n, "free_kb": 9000000, "vol": "/x", "tot": 1, "path": "/x/s", "kb": 1000},
        {"t": n, "free_kb": 9000000, "vol": "/x", "tot": 1, "path": "/x/s", "kb": 2000},
        {"t": n, "free_kb": 9000000, "vol": "/x", "tot": 1, "path": "/x/s", "kb": 3000, "partial": True}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
check "same-second rows still flag a newer incomplete reading" '[[ "$($G report 1)" == *"a newer reading is incomplete"* ]]'

# a gap that a later scan repaired is not listed, a newer incomplete reading is flagged
python3 - "$LOG" <<'PYEOF'
import json, sys, time
n = int(time.time())
V = "/x"
rows = [{"t": n - 900, "free_kb": 9000000, "vol": V, "path": "/x/fixed", "kb": None},
        {"t": n - 600, "free_kb": 9000000, "vol": V, "path": "/x/fixed", "kb": 2048},
        {"t": n - 900, "free_kb": 9000000, "vol": V, "path": "/x/g", "kb": 1024},
        {"t": n - 600, "free_kb": 9000000, "vol": V, "path": "/x/g", "kb": 2048},
        {"t": n - 300, "free_kb": 9000000, "vol": V, "path": "/x/g", "kb": 4096, "partial": True},
        {"t": n - 100, "free_kb": 9000000, "vol": V, "path": "/x/stillgap", "kb": None}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
rep=$($G report 1)
check "a repaired gap is not listed, a standing one is" '[[ "$rep" == *"timed out or unreadable"*"/x/stillgap"* ]] && [[ "$rep" != *"timed out or unreadable"*"/x/fixed"* ]]'
check "growth names its size basis and flags a newer incomplete reading" '[[ "$rep" == *"at the last complete scan"* && "$rep" == *"a newer reading is incomplete"* ]]'

# `..` through a symlink means what the filesystem says, not what string normalisation says
mkdir -p "$T/s1/cache" "$T/s2/sub" "$T/s2/cache"; ln -s "$T/s2/sub" "$T/s1/link"; head -c 3145728 /dev/zero > "$T/s2/cache/f"
: > "$LOG"; MEGAVIBE_DISK_GROWTH_PATHS="$T/s1/link/../cache" $G scan >/dev/null
check "a path with .. through a symlink is measured where the filesystem resolves it" '[ "$(tail -1 "$LOG" | jq .kb)" -gt 3000 ]'
check "an unavailable volume: scan prints sizes, fails, and says nothing was recorded" 'o=$(MEGAVIBE_DISK_PATH="$T/missing" $G scan 2>&1); rc=$?; [ $rc = 1 ] && [[ "$o" == *"MB"* && "$o" == *"0 of 2 measurements were recorded"* ]]'

# a scan of another volume does not hide the free-space trend
: > "$LOG"; $G record --force; $G record --force
MEGAVIBE_DISK_PATH=/dev MEGAVIBE_DISK_GROWTH_PATHS="$T/a" $G scan >/dev/null
check "the trend volume follows the newest free-space row, not a later scan of another volume" 'echo "$($G report 1)" | grep -q "^disk growth: 2 free-space samples"'

# the home prefix is shortened at the start of a path only
mkdir -p "$T/hm/dir" "$T/hmx/dir"; head -c 51200 /dev/zero > "$T/hmx/dir/f"
check "a path that merely starts with the home path is not shortened" 'o=$(HOME="$T/hm" MEGAVIBE_DISK_GROWTH_PATHS="$T/hmx/dir" $G scan); [[ "$o" == *"$T/hmx/dir"* && "$o" != *"~x"* ]]'

# a dangling symlink (a disconnected drive) is a gap, never a complete zero
ln -s "$T/gone" "$T/dangling"
: > "$LOG"; MEGAVIBE_DISK_GROWTH_PATHS="$T/dangling" $G scan >/dev/null
check "a dangling symlink is a gap, not kb 0" '[ "$(tail -1 "$LOG" | jq -c .kb)" = null ] && [ "$(tail -1 "$LOG" | jq .partial)" = null ]'
mkdir -p "$T/gone"; head -c 4194304 /dev/zero > "$T/gone/f"
MEGAVIBE_DISK_GROWTH_PATHS="$T/dangling" $G scan >/dev/null
check "after the target returns, no growth is invented from the gap" '[[ "$($G report 1)" != *"+4.0 MB"* ]]'

# one statvfs per sample
check "record reads the volume once" 'python3 - "$REPO/scripts" <<PYEOF
import sys, importlib.util
spec = importlib.util.spec_from_file_location("dg", sys.argv[1] + "/disk-growth.py"); dg = importlib.util.module_from_spec(spec); spec.loader.exec_module(dg)
n = [0]; real = dg.shutil.disk_usage
def counting(p): n[0] += 1; return real(p)
dg.shutil.disk_usage = counting
dg.record(True)
sys.exit(0 if n[0] == 1 else 1)
PYEOF'

# a dash-prefixed watched path is a path
mkdir -p "$T/-dash" && head -c 51200 /dev/zero > "$T/-dash/f"
: > "$LOG"; (cd "$T" && MEGAVIBE_DISK_GROWTH_PATHS="-dash" $G scan >/dev/null)
check "dash-prefixed watched path is measured, not parsed as an option" '[ "$(tail -1 "$LOG" | jq .kb)" -gt 0 ] 2>/dev/null'

# a du with unreadable parts is flagged as a lower bound and never compared
mkdir -p "$T/p/locked"; head -c 102400 /dev/zero > "$T/p/locked/f"; chmod 000 "$T/p/locked"
: > "$LOG"; MEGAVIBE_DISK_GROWTH_PATHS="$T/p" $G scan >/dev/null
chmod 755 "$T/p/locked"
check "unreadable subtree marks the row partial" '[ "$(tail -1 "$LOG" | jq .partial)" = true ]'
python3 - "$LOG" <<'PYEOF'
import json, sys, time
n = int(time.time())
rows = [{"t": n - 600, "free_kb": 9000000, "path": "/x/part", "kb": 0, "partial": True},
        {"t": n - 300, "free_kb": 9000000, "path": "/x/part", "kb": 4096, "partial": True},
        {"t": n - 600, "free_kb": 9000000, "path": "/x/full", "kb": 1000},
        {"t": n - 400, "free_kb": 9000000, "path": "/x/full", "kb": 0, "partial": True},
        {"t": n - 200, "free_kb": 9000000, "path": "/x/full", "kb": 3048}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PYEOF
rep=$($G report 1)
check "a never-complete directory is compared on its readable part, labelled" '[[ "$rep" == *"readable part only"* && "$rep" == *"+4.0 MB"* ]]'
check "partial reading left out of a complete series" '[[ "$rep" == *"1 partial reading(s) left out"* ]] && [[ "$rep" == *"+2.0 MB"* ]]'

# report without directory rows says what to run
: > "$LOG"; $G record --force; $G record --force
check "report without scans points at scan" '[[ "$($G report 1)" == *"growth scan"* ]]'

# foreign rows, future-dated rows, a superscript digit in MINS, an unwritable log dir
echo '{"t": 1, "other": 2}' >> "$LOG"
check "report survives a foreign row" '$G report 99999 >/dev/null'
python3 -c 'import json,os,sys,time; open(sys.argv[1],"a").write(json.dumps({"t": int(time.time())+86400, "free_kb": 1, "vol": os.path.abspath(os.path.expanduser("~")), "tot": __import__("shutil").disk_usage(os.path.expanduser("~")).total // 1024})+"\n")' "$LOG"
n=$(rows); MEGAVIBE_DISK_GROWTH_MINS=² $G record
check "future-dated last row does not block an unforced sample" '[ "$(rows)" = $((n + 1)) ]'
printf x > "$T/notadir"
check "unwritable log dir: record exits quietly" 'MEGAVIBE_DISK_GROWTH_DIR="$T/notadir/x" $G record --force 2>/dev/null; [ $? = 0 ]'
check "unwritable log dir: scan fails but still prints the sizes" 'o=$(MEGAVIBE_DISK_GROWTH_DIR="$T/notadir/x" $G scan 2>/dev/null); rc=$?; [ $rc = 1 ] && [[ "$o" == *"MB"* && "$o" == *"$T/a"* ]]'
: > "$LOG"; chmod 444 "$LOG"
check "read-only log file: scan fails but still prints the sizes" 'o=$($G scan 2>/dev/null); rc=$?; [ $rc = 1 ] && [[ "$o" == *"MB"* ]]'
chmod 644 "$LOG"; chmod 755 "$T/log"

# non-finite, boolean and non-UTF-8 content in the log is skipped, not trusted
printf '%s\n' '{"t": NaN, "free_kb": 1}' '{"t": true, "free_kb": 1}' '{"t": 1, "free_kb": true}' '{"t": Infinity, "free_kb": 1}' > "$LOG"
check "NaN, boolean and Infinity rows are ignored" '[[ "$($G report 1)" == *"no samples yet"* ]]'
printf '\xff\xfe not utf8\n' > "$LOG"
$G record --force
check "invalid UTF-8 in the log does not stop sampling" 'tail -1 "$LOG" | jq -e .free_kb >/dev/null'

# torn line + rotation
python3 - "$LOG" <<'PYEOF'
import json, sys, time
p = sys.argv[1]
with open(p, "w") as f:
    f.write("not json\n")
    for i in range(20000):
        f.write(json.dumps({"t": int(time.time()) - 100000 + i, "free_kb": 5000000, "path": "/x/%d" % (i % 3), "kb": i}) + "\n")
PYEOF
$G record --force
check "rotation trims the log" '[ "$(rows)" -le 4001 ]'
check "rotation keeps the newest sample" '[ "$(tail -1 "$LOG" | jq .free_kb)" -gt 0 ] && [ "$(tail -1 "$LOG" | jq .t)" -ge "$(( $(date +%s) - 60 ))" ]'
check "torn line was dropped, log parses fully" 'jq -e . "$LOG" >/dev/null'

# default list: only directories that exist here, IDE and VM entries included, other apps' containers not
H="$T/home"; mkdir -p "$H/.orbstack" "$H/Library/Application Support/JetBrains" "$H/.cargo" "$H/Library/Caches"
check "default list keeps existing directories" 'l=$(env -u MEGAVIBE_DISK_GROWTH_PATHS HOME="$H" $G paths); [[ "$l" == *"$H/.orbstack"* && "$l" == *"JetBrains"* && "$l" == *"$H/.cargo"* ]]'
check "default list drops missing directories" 'l=$(env -u MEGAVIBE_DISK_GROWTH_PATHS HOME="$H" $G paths); [[ "$l" != *".colima"* && "$l" != *".ollama"* ]]'
check "docker desktop container dir is not watched by default" '! env -u MEGAVIBE_DISK_GROWTH_PATHS $G paths | grep -q com.docker.docker'

# EXTRA_PATHS adds to the list in effect and never replaces it
mkdir -p "$T/x1" "$T/x2"
check "extra paths are appended after an override, absolute and deduplicated" 'l=$(MEGAVIBE_DISK_GROWTH_EXTRA_PATHS="$T/x1:$T/a:$T/x2:$T/x1" $G paths | paste -sd, -); [ "$l" = "$T/a,$T/b,$T/x1,$T/x2" ]'
check "extra paths are appended to the default list too" 'l=$(env -u MEGAVIBE_DISK_GROWTH_PATHS HOME="$T/home" MEGAVIBE_DISK_GROWTH_EXTRA_PATHS="$T/x1" $G paths); [[ "$l" == *"$T/home/.cargo"* && "$l" == *"$T/x1" ]]'
check "a listed extra that does not exist is a gap, not dropped" '[[ "$(: > "$LOG"; MEGAVIBE_DISK_GROWTH_PATHS="$T/a" MEGAVIBE_DISK_GROWTH_EXTRA_PATHS="$T/nope" $G scan)" == *"$T/nope"*"gap"* ]]'
check "a tilde in an extra path is expanded" 'l=$(HOME="$T/home" MEGAVIBE_DISK_GROWTH_PATHS="$T/a" MEGAVIBE_DISK_GROWTH_EXTRA_PATHS="~/.cargo" $G paths); [[ "$l" == *"$T/home/.cargo" ]]'

# VM disk images: the general rule once, the user's own hint next to its path, text printed and never run
H="$T/home"; mkdir -p "$H/.colima/vm" "$H/.cache"; head -c 51200 /dev/zero > "$H/.colima/vm/f"
HF="$T/hints"
printf '# comment line\n%s\t%s\n%s\t%s\n' "$H/.colima" 'run: colima prune && touch '"$T"'/ran $(touch '"$T"'/ran2)' "$H/.cache" 'unrelated' > "$HF"
vo=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima:$H/.cache" $G scan)
check "a watched VM directory gets the general reclaim rule" '[[ "$vo" == *"may not shrink when the guest frees space"* && "$vo" == *"never runs one"* ]]'
check "the user hint is printed next to its path" '[[ "$vo" == *"hint for ~/.colima: run: colima prune"* ]]'
check "a hint for a path that is not scanned is not printed" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima" $G scan); [[ "$o" != *"hint for ~/.cache"* ]]'
check "hint text is never executed" '[ ! -e "$T/ran" ] && [ ! -e "$T/ran2" ]'
check "no VM directory, no rule and no hint" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$T/nohints" MEGAVIBE_DISK_GROWTH_PATHS="$T/a" $G scan); [[ "$o" != *"disk images"* && "$o" != *"hint for"* ]]'
check "a missing hints file is no hints, not an error" 'HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$T/nohints" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima" $G scan >/dev/null'
printf '%s\t%s\n' "$H/.colima" "$(printf 'bell\a and escape\033[31m red')" > "$HF"
check "control characters in a hint are stripped" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima" $G scan); [[ "$o" == *"bell and escape[31m red"* ]] && ! printf %s "$o" | grep -q "$(printf "\033")"'
: > "$LOG"; HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima" $G scan >/dev/null
check "report shows the same rule and hint" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.colima" $G report 1); [[ "$o" == *"may not shrink when the guest frees space"* && "$o" == *"hint for ~/.colima"* ]]'

# F-fixes of the follow-up review: a malformed hints file never breaks scan or report
mkdir -p "$H/.lima/d"; head -c 51200 /dev/zero > "$H/.lima/d/f"
printf '~bad\0name/x\tbroken\n%s\t%s\n%s\t%s\n' "$H/.lima" 'good lima hint' "/" 'root hint' > "$HF"
check "a NUL byte in a hint path skips that line, the others still print" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan 2>&1); [[ "$o" == *"hint for ~/.lima: good lima hint"* && "$o" != *Traceback* ]]'
check "a hint for / matches every watched directory" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan); [[ "$o" == *"root hint"* ]]'
check "a trailing slash does not hide the VM note" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$T/nohints" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima/" $G scan); [[ "$o" == *"may not shrink"* ]]'
printf '%s\t%s\n' "$H/.minikube" 'gap hint' > "$HF"
: > "$LOG"; HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.minikube" $G scan >/dev/null
check "report keeps the hint of a directory that has only a gap" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.minikube" $G report 1); [[ "$o" == *"hint for ~/.minikube: gap hint"* ]]'
check "the VM sentence does not claim every runtime needs a manual reclaim" 'o=$(HOME="$H" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan); [[ "$o" == *"some runtimes hand freed blocks back on their own"* ]]'

# a BOM, a tab inside the text, the sentence naming its directory, hints shown even when the log cannot be written
printf '\xef\xbb\xbf%s\t%s\n' "$H/.lima" 'first<TAB>' > "$HF"
sed -i.bak 's/<TAB>/\tsecond/' "$HF"; rm -f "$HF.bak"
check "a BOM does not break the first hint and a tab becomes a space" 'o=$(HOME="$H" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan); [[ "$o" == *"hint for ~/.lima: first second"* ]]'
check "the VM sentence names the directory it is about" 'o=$(HOME="$H" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan); [[ "$o" == *"images (~/.lima)"* ]]'
check "hints are printed even when the log cannot be written" 'o=$(HOME="$H" MEGAVIBE_DISK_GROWTH_DIR="$T/notadir/x" MEGAVIBE_DISK_RECLAIM_HINTS_FILE="$HF" MEGAVIBE_DISK_GROWTH_PATHS="$H/.lima" $G scan 2>/dev/null); [[ "$o" == *"hint for ~/.lima"* && "$o" == *"may not shrink"* ]]'

# the hook records free space only: no du, and no policy or level variable passed to the sampler, whatever the disk level is
cat > "$T/stub.sh" <<'STUBEOF'
#!/bin/bash
case "$1" in level) echo LOW ;; growth) printf '%s\n' "$*" >> "$STUB_LOG" ;; *) exit 0 ;; esac
STUBEOF
chmod +x "$T/stub.sh"
hook() { DISK_SCRIPT="$T/stub.sh" DISK_LEVEL_FILE="$T/level" DISK_STAMP_FILE="$T/stamp" DISK_MINS=0 STUB_LOG="$T/stub.log" bash "$REPO/template/.claude/hooks/disk-midsession.sh"; }
hook >/dev/null; hook >/dev/null
check "hook calls growth record, with no other argument, on every call, at LOW too" '[ "$(paste -sd, "$T/stub.log")" = "growth record,growth record" ]'
msg=$(rm -f "$T/level" "$T/stamp"; hook)
check "the transition message points at growth scan" '[[ "$msg" == *"growth scan"* ]]'

# the disk-watch.sh front door
check "disk-watch.sh growth paths dispatches" '[ "$(bash $REPO/scripts/disk-watch.sh growth paths)" = "$T/a
$T/b" ]'
check "disk-watch.sh growth scan dispatches" 'bash $REPO/scripts/disk-watch.sh growth scan | grep -q "disk growth scan"'

printf 'disk-growth: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
