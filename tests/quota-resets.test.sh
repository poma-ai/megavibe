#!/usr/bin/env bash
# Synthetic records only; provider CLIs and notification transports are tripwires.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/quota-resets-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" CLAUDE_CONFIG_DIR="$T/home/.claude"
export MEGAVIBE_CODEX_HOME="$T/codex" MEGAVIBE_NOW=1800000000
export MEGAVIBE_USAGE_FILE="$T/claude.jsonl" MEGAVIBE_QUOTA_DIR="$T/ledger"
mkdir -p "$HOME" "$T/bin" "$MEGAVIBE_CODEX_HOME/sessions/x"
export QUOTA_TRIPWIRE="$T/quota-called" NOTIFY_LOG="$T/notified"
for cli in codex claude curl wget; do
  cat > "$T/bin/$cli" <<'SH'
#!/bin/sh
echo called >> "$QUOTA_TRIPWIRE"
exit 99
SH
  chmod +x "$T/bin/$cli"
done
for cli in osascript notify-send; do
  cat > "$T/bin/$cli" <<'SH'
#!/bin/sh
echo notified >> "$NOTIFY_LOG"
SH
  chmod +x "$T/bin/$cli"
done
export PATH="$T/bin:$PATH"
PASS=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else printf 'FAIL: %s\n' "$1"; exit 1; fi; }
qr() { bash "$REPO/scripts/quota-resets.sh" "$@"; }
bad() { if qr "$@" > "$T/out" 2> "$T/err"; then return 1; else [ "$?" = 2 ]; fi; }
check 'due inert without ledger' '[ -z "$(qr due)" ] && [ ! -e "$MEGAVIBE_QUOTA_DIR" ]'
check 'list does not opt in' 'qr list | jq -e ".credits == [] and (.windows | length == 4)" >/dev/null && [ ! -e "$MEGAVIBE_QUOTA_DIR" ]'
mkdir -p "$T/cwd"
check 'empty ledger setting uses the default, not cwd' '(cd "$T/cwd" && MEGAVIBE_QUOTA_DIR= qr add codex empty-dir 1800090000) && [ -z "$(ls -A "$T/cwd")" ] && [ -n "$(ls "$MEGAVIBE_HOME/personal/quota-resets")" ]'
check 'reject timezone-less date' 'bad add codex bad 2027-01-16T09:00:00'
check 'reject past credit' 'bad add codex bad "$MEGAVIBE_NOW"'
check 'reject shell syntax in ID' 'bad add codex "a;false" 1800003600'
check 'rejected add or done does not opt in' 'bad done nothing-here && [ ! -e "$MEGAVIBE_QUOTA_DIR" ]'
check 'one-digit fractional expiry accepted' 'qr add codex frac-credit 2027-01-16T18:00:00.1+01:00 && qr done frac-credit'
check 'watch prompt relays reminder lines' 'grep -q "starting with \`! quota-reset:\`" "$REPO/template/.claude/skills/watch/SKILL.md"'
qr add codex trial 1800003601
check 'outside 60 minutes quiet' '[ -z "$(qr due)" ]'
MEGAVIBE_NOW=1800000001 qr due --peek > "$T/due"
check 'exactly 60 minutes inclusive and human instruction' 'grep -Eq "USER ACTION ONLY.*trial.*open /usage yourself" "$T/due"'
check 'peek does not mark' 'MEGAVIBE_NOW=1800000001 qr due --peek | grep -Eq trial'
MEGAVIBE_NOW=1800000001 qr due > "$T/due"
check 'already reminded quiet' '[ -z "$(MEGAVIBE_NOW=1800000001 qr due)" ]'
qr add codex trial 1800003601
check 're-add idempotent, receipt preserved' '[ -z "$(MEGAVIBE_NOW=1800000001 qr due)" ]'
check 'conflicting ID rejected' 'bad add codex trial 1800003602'
qr add codex expired 1800000002
check 'expiry exactly now is not redeemable' '[ -z "$(MEGAVIBE_NOW=1800000002 qr due)" ]'
qr done trial
qr done trial
check 'done idempotent, no provider action' 'qr list | jq -e ".credits[] | select(.id == \"trial\") | .status == \"done\"" >/dev/null'
check 'done unknown fails' 'bad done missing'
check 'peek notify incompatible' 'bad due --peek --notify'
qr done expired

# ISO8601 offsets, milliseconds rejection and safe local notifications.
qr add codex iso 2027-01-15T10:00:00+01:00
check 'ISO offset normalized' 'qr list | jq -e ".credits[] | select(.id == \"iso\") | .expires_at == 1800000000 + 3600" >/dev/null'
check 'CLI milliseconds rejected' 'bad add codex ms 1800000000000'
qr due --notify > "$T/due"
check 'optional desktop notification' '[ -s "$NOTIFY_LOG" ] && grep -Eq iso "$T/due"'
check 'notification not repeated' '[ -z "$(qr due --notify)" ] && [ "$(wc -l < "$NOTIFY_LOG" | tr -d " ")" = 1 ]'
qr done iso

# Saved observations include both providers/windows, never sid or credit balances.
cat > "$MEGAVIBE_USAGE_FILE" <<'JSON'
not JSON
{"t":1799996400,"sid":"omit-this","sd":{"p":80,"r":1800010000},"fh":{"p":20,"r":1800006000000}}
{"t":1800000000,"sd":{"p":90,"r":"2027-01-15T10:46:40Z"},"fh":{"p":25,"r":1800006000}}
{"t":1800000001,"sd":{"p":100,"r":1800010000}}
JSON
cat > "$MEGAVIBE_CODEX_HOME/sessions/x/rollout-fixture.jsonl" <<'JSON'
{"timestamp":"2027-01-15T07:00:00Z","payload":{"rate_limits":{"limit_id":"codex","secondary":{"window_minutes":10080,"used_percent":90,"resets_at":1800010000},"primary":{"window_minutes":300,"used_percent":10,"resets_at":1800006000},"credits":{"has_credits":true,"balance":"100","unlimited":false}}}}
{"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"limit_id":"other-model","primary":{"window_minutes":10080,"used_percent":100,"resets_at":1800010000}}}}
JSON
qr observe
check 'both windows and providers parsed; future rows ignored' 'qr list | jq -e "(.windows | all(.latest != null)) and (.windows[] | select(.provider == \"claude\" and .window == \"weekly\") | .latest.used_percent == 90)" >/dev/null'
check 'no session metadata or billing credits saved' '! grep -rEq "omit-this|balance|has_credits" "$MEGAVIBE_QUOTA_DIR"'
check 'milliseconds normalized' 'qr list | jq -e ".windows[] | select(.provider == \"claude\" and .window == \"five-hour\") | .latest.resets_at == 1800006000" >/dev/null'
qr add claude pressure 1800020000
check 'estimate exhausts within hour before reset' 'qr due | grep -Eq "pressure.*estimated to exhaust"'
check 'pressure deduped' '[ -z "$(qr due)" ]'
check 'separate expiry reminder after pressure' 'MEGAVIBE_NOW=1800016400 qr due | grep -Eq "pressure.*expires within"'
qr done pressure

# New isolated ledger for stale, reset, rate and cross-machine cases.
# Remove the future-row fixture before advancing the clock for freshness tests.
jq -Rc 'fromjson? | select(.t != 1800000001)' "$MEGAVIBE_USAGE_FILE" > "$T/stale-source.jsonl"
export MEGAVIBE_USAGE_FILE="$T/stale-source.jsonl"
export MEGAVIBE_QUOTA_DIR="$T/second"
qr add claude stale 1800020000
check 'stale reading cannot trigger pressure' '[ -z "$(MEGAVIBE_NOW=1800002101 qr due)" ]'
check '35-minute freshness boundary inclusive' 'MEGAVIBE_NOW=1800002100 qr due --peek | grep -Eq stale'
qr done stale
qr add codex billing-is-not-reset 1800020000
check 'one point cannot forecast from a billing balance' '[ -z "$(qr due)" ]'
qr done billing-is-not-reset
cat >> "$MEGAVIBE_USAGE_FILE" <<'JSON'
{"t":1800000010,"sd":{"p":1,"r":1800600000}}
JSON
qr add claude new-window 1800020000
check 'early reset replaces old high window' '[ -z "$(MEGAVIBE_NOW=1800000010 qr due)" ]'
qr done new-window
qr add codex portable 1800003600
qr due > "$T/portable"
mkdir -p "$T/peer"
cp "$MEGAVIBE_QUOTA_DIR/"*.json "$T/peer/"
check 'receipts portable to another machine' '[ -z "$(MEGAVIBE_QUOTA_DIR="$T/peer" qr due)" ]'
MEGAVIBE_QUOTA_DIR="$T/peer" qr done portable
cp "$T/peer/"*.json "$MEGAVIBE_QUOTA_DIR/"
check 'union sync propagates done' 'qr list | jq -e ".credits[] | select(.id == \"portable\") | .status == \"done\"" >/dev/null'

# Malformed ledger fails closed, keeps evidence, and prints no raw contents.
printf '{"private":"do-not-echo"}\n' > "$MEGAVIBE_QUOTA_DIR/broken.json"
check 'damaged ledger fails without reminders' 'bad due && [ ! -s "$T/out" ] && ! grep -Eq do-not-echo "$T/err"'
check 'damaged ledger not overwritten' 'grep -Eq do-not-echo "$MEGAVIBE_QUOTA_DIR/broken.json"'
export MEGAVIBE_QUOTA_DIR="$T/fifo-ledger"
mkdir -p "$MEGAVIBE_QUOTA_DIR"
mkfifo "$MEGAVIBE_QUOTA_DIR/fifo.json"
check 'FIFO rejected without opening' 'bad list'

# Concurrent contenders may return busy (2); exactly one emits/records the notice.
export MEGAVIBE_QUOTA_DIR="$T/concurrent"
qr add codex concurrent 1800003600
qr due > "$T/c1" 2>/dev/null & p1=$!
qr due > "$T/c2" 2>/dev/null & p2=$!
wait "$p1" || [ "$?" = 2 ]
wait "$p2" || [ "$?" = 2 ]
check 'local concurrent dedup' '[ "$(cat "$T/c1" "$T/c2" | wc -l | tr -d " ")" = 1 ]'

# A stale session's lower reading in the same epoch must not hide a 100% reading.
saved_usage=$MEGAVIBE_USAGE_FILE
export MEGAVIBE_QUOTA_DIR="$T/peak" MEGAVIBE_USAGE_FILE="$T/peak.jsonl"
printf '%s\n' '{"t":1799999000,"sd":{"p":100,"r":1800050000}}' '{"t":1799999900,"sd":{"p":88,"r":1800050000}}' > "$MEGAVIBE_USAGE_FILE"
qr add claude peak-credit 1800080000
check 'stale lower reading cannot hide an exhausted window' 'qr due | grep -Eq "peak-credit.*may be needed"'
# Two sessions report the same reset a couple of seconds apart: still one window.
export MEGAVIBE_QUOTA_DIR="$T/jitter" MEGAVIBE_USAGE_FILE="$T/jitter.jsonl"
printf '%s\n' '{"t":1799996400,"sd":{"p":88,"r":1800010000}}' '{"t":1800000000,"sd":{"p":97,"r":1800010002}}' > "$MEGAVIBE_USAGE_FILE"
qr add claude jitter-credit 1800080000
check 'reset jitter of 2 s still forecasts exhaustion' 'qr due | grep -Eq "jitter-credit.*may be needed"'
# A row seconds after a weekly reset can carry the previous week's percentage
# under the new reset stamp; it must not pin the whole week at that value.
export MEGAVIBE_QUOTA_DIR="$T/carry" MEGAVIBE_USAGE_FILE="$T/carry.jsonl"
R=$((MEGAVIBE_NOW + 600000)); O=$((R - 604800))
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n{"t":%s,"sd":{"p":6,"r":%s}}\n{"t":%s,"sd":{"p":6,"r":%s}}\n' $((O + 5)) $R $((O + 10)) $R $((MEGAVIBE_NOW - 60)) $R > "$MEGAVIBE_USAGE_FILE"
qr add claude carry-credit 1800900000
check 'carried-over reading at a reset does not trigger pressure' '[ -z "$(qr due)" ]'
# A tick in the first two minutes, with only the carried-over row, waits too.
export MEGAVIBE_QUOTA_DIR="$T/carry-only" MEGAVIBE_USAGE_FILE="$T/carry-only.jsonl"
R=$((MEGAVIBE_NOW + 604800 - 30))
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n' $((MEGAVIBE_NOW - 25)) $R > "$MEGAVIBE_USAGE_FILE"
qr add claude carry-only-credit 1800900000
check 'only a carried-over row means unknown, not exhausted' '[ -z "$(qr due)" ] && qr list | jq -e ".credits[0].reminded == []" >/dev/null'
# An impossible reset (beyond one window ahead) must not hide a real 100% reading.
export MEGAVIBE_QUOTA_DIR="$T/far" MEGAVIBE_USAGE_FILE="$T/far.jsonl"
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n{"t":%s,"sd":{"p":3,"r":1830000000}}\n' $((MEGAVIBE_NOW - 100)) $((MEGAVIBE_NOW + 50000)) $((MEGAVIBE_NOW - 50)) > "$MEGAVIBE_USAGE_FILE"
qr add claude far-credit 1800900000
check 'impossible far-future reset cannot hide an exhausted window' 'qr due | grep -Eq "far-credit.*may be needed"'
# After an early reset, a stale session re-logging the old window at 100% must
# not bring the old window back.
export MEGAVIBE_QUOTA_DIR="$T/early" MEGAVIBE_USAGE_FILE="$T/early.jsonl"
E1=$((MEGAVIBE_NOW + 10000)); E2=$((MEGAVIBE_NOW + 600000))
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n{"t":%s,"sd":{"p":5,"r":%s}}\n{"t":%s,"sd":{"p":100,"r":%s}}\n' $((MEGAVIBE_NOW - 300)) $E1 $((MEGAVIBE_NOW - 200)) $E2 $((MEGAVIBE_NOW - 100)) $E1 > "$MEGAVIBE_USAGE_FILE"
qr add claude early-credit 1800900000
check 'stale old-window reading after an early reset is ignored' '[ -z "$(qr due)" ]'
# A stale session's later, lower reading must not slow the pace estimate: 80%
# two hours ago and 96% twenty minutes ago exhaust before a reset 20 min away.
export MEGAVIBE_QUOTA_DIR="$T/pacepeak" MEGAVIBE_USAGE_FILE="$T/pacepeak.jsonl"
R=$((MEGAVIBE_NOW + 1200))
printf '{"t":%s,"sd":{"p":80,"r":%s}}\n{"t":%s,"sd":{"p":96,"r":%s}}\n{"t":%s,"sd":{"p":85,"r":%s}}\n' $((MEGAVIBE_NOW - 7200)) $R $((MEGAVIBE_NOW - 1200)) $R $MEGAVIBE_NOW $R > "$MEGAVIBE_USAGE_FILE"
qr add claude pacepeak-credit 1800900000
check 'stale lower reading cannot hide the forecast exhaustion' 'qr due | grep -Eq "pacepeak-credit.*may be needed"'
# An old peak with nothing above it since means usage stopped: no forecast.
export MEGAVIBE_QUOTA_DIR="$T/oldpeak" MEGAVIBE_USAGE_FILE="$T/oldpeak.jsonl"
R=$((MEGAVIBE_NOW + 86400))
printf '{"t":%s,"sd":{"p":80,"r":%s}}\n{"t":%s,"sd":{"p":96,"r":%s}}\n{"t":%s,"sd":{"p":85,"r":%s}}\n' $((MEGAVIBE_NOW - 18000)) $R $((MEGAVIBE_NOW - 10800)) $R $MEGAVIBE_NOW $R > "$MEGAVIBE_USAGE_FILE"
qr add claude oldpeak-credit 1800900000
check 'an old peak does not forecast exhaustion' '[ -z "$(qr due)" ]'
# Compaction keeps six hours before the peak, so a saved baseline older than six
# hours before the newest row still supports the forecast.
export MEGAVIBE_QUOTA_DIR="$T/basekeep" MEGAVIBE_USAGE_FILE="$T/basekeep.jsonl"
R=$((MEGAVIBE_NOW + 7200))
printf '{"t":%s,"sd":{"p":80,"r":%s}}\n{"t":%s,"sd":{"p":96,"r":%s}}\n{"t":%s,"sd":{"p":85,"r":%s}}\n' $((MEGAVIBE_NOW - 22500)) $R $((MEGAVIBE_NOW - 1800)) $R $MEGAVIBE_NOW $R > "$MEGAVIBE_USAGE_FILE"
qr observe
: > "$T/basekeep-empty.jsonl"
qr add claude basekeep-credit 1800900000
check 'compaction keeps the baseline six hours before the peak' 'MEGAVIBE_USAGE_FILE="$T/basekeep-empty.jsonl" qr due | grep -Eq "basekeep-credit.*may be needed"'
# Empty source variables mean the default logs, as in usage-route.sh.
export MEGAVIBE_QUOTA_DIR="$T/emptysrc"
mkdir -p "$MEGAVIBE_HOME/usage" "$T/emptysrc-cwd"
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n' $((MEGAVIBE_NOW - 60)) $((MEGAVIBE_NOW + 86400)) > "$MEGAVIBE_HOME/usage/claude.jsonl"
qr add claude emptysrc-credit 1800900000
check 'empty MEGAVIBE_USAGE_FILE reads the default log' '(cd "$T/emptysrc-cwd" && MEGAVIBE_USAGE_FILE= MEGAVIBE_CODEX_HOME= CODEX_HOME= qr due) | grep -Eq "emptysrc-credit.*may be needed"'
rm -f "$MEGAVIBE_HOME/usage/claude.jsonl"
# A usage log that is a symlink to a regular file is read like the file itself.
export MEGAVIBE_QUOTA_DIR="$T/symlog"
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n' $((MEGAVIBE_NOW - 60)) $((MEGAVIBE_NOW + 86400)) > "$T/symlog-target.jsonl"
ln -s "$T/symlog-target.jsonl" "$T/symlog.jsonl"
export MEGAVIBE_USAGE_FILE="$T/symlog.jsonl"
qr add claude symlog-credit 1800900000
check 'a symlinked usage log still drives pressure reminders' 'qr due | grep -Eq "symlog-credit.*may be needed"'
# An old peak followed by days of a stale session's lower rows keeps the ledger
# bounded: only six hours before the latest row are kept.
export MEGAVIBE_QUOTA_DIR="$T/bounded" MEGAVIBE_USAGE_FILE="$T/bounded.jsonl"
R=$((MEGAVIBE_NOW + 259200))
{ printf '{"t":%s,"sd":{"p":90,"r":%s}}\n' $((MEGAVIBE_NOW - 259200)) $R
  i=0; while [ $i -lt 2160 ]; do printf '{"t":%s,"sd":{"p":80,"r":%s}}\n' $((MEGAVIBE_NOW - 259000 + i * 120)) $R; i=$((i + 1)); done; } > "$MEGAVIBE_USAGE_FILE"
qr observe
check 'compaction stays bounded behind an old peak' '[ "$(find "$MEGAVIBE_QUOTA_DIR" -name "*.json" | wc -l)" -le 800 ]'
# Compaction keeps the row that sets the epoch's reset stamp (it fixes the settle
# window); otherwise a carried-over 100% row would count from saved rows alone.
export MEGAVIBE_QUOTA_DIR="$T/anchor" MEGAVIBE_USAGE_FILE="$T/anchor.jsonl"
O=$((MEGAVIBE_NOW - 600)); R=$((O + 604800))
printf '{"t":%s,"sd":{"p":100,"r":%s}}\n{"t":%s,"sd":{"p":1,"r":%s}}\n{"t":%s,"sd":{"p":1,"r":%s}}\n{"t":%s,"sd":{"p":1,"r":%s}}\n' $((O + 150)) $R $((O + 160)) $((R + 60)) $((O + 170)) $R $((O + 300)) $R > "$MEGAVIBE_USAGE_FILE"
MEGAVIBE_NOW=$((O + 400)) qr observe
: > "$T/anchor-empty.jsonl"
qr add claude anchor-credit 1800900000
check 'compaction keeps the epoch anchor, so carry-over stays excluded' '[ -z "$(MEGAVIBE_NOW=$((O + 400)) MEGAVIBE_USAGE_FILE="$T/anchor-empty.jsonl" qr due)" ]'
export MEGAVIBE_USAGE_FILE="$saved_usage"
if [ "$(uname)" = Darwin ]; then
  mkdir -p "$T/aclparent" && /bin/chmod +a "everyone allow read,list,search,file_inherit,directory_inherit" "$T/aclparent"
  MEGAVIBE_QUOTA_DIR="$T/aclparent/new" qr add codex acl-credit 1800090000
  check 'a new ledger under an ACL parent keeps no ACL' '! /bin/ls -lde "$T/aclparent/new" "$T/aclparent/new"/*.json | grep -Eq "^ *[0-9]+: "'
  mkdir -p "$T/aclparent/existing"
  ln -s "$T/aclparent/existing" "$T/acl-link"
  check 'a symlink to a ledger directory with an ACL is refused' 'MEGAVIBE_QUOTA_DIR="$T/acl-link" bad add codex acl-credit3 1800090000 && grep -q "access control list" "$T/err"'
  check 'an existing ledger directory with an ACL is refused and untouched' 'MEGAVIBE_QUOTA_DIR="$T/aclparent/existing" bad add codex acl-credit2 1800090000 && grep -q "access control list" "$T/err" && [ -z "$(ls -A "$T/aclparent/existing")" ] && /bin/ls -lde "$T/aclparent/existing" | grep -Eq "^ *[0-9]+: "'
fi
# A null limit_id is an older Codex record (usage-route.sh accepts it); nine
# fractional digits must parse on Python 3.9 too.
export MEGAVIBE_QUOTA_DIR="$T/nullid" MEGAVIBE_CODEX_HOME="$T/codex-nullid"
mkdir -p "$MEGAVIBE_CODEX_HOME/sessions/y"
printf '%s\n' '{"timestamp":"2027-01-15T07:59:00.123456789Z","payload":{"rate_limits":{"limit_id":null,"primary":{"window_minutes":10080,"used_percent":100,"resets_at":1800050000}}}}' > "$MEGAVIBE_CODEX_HOME/sessions/y/rollout-null.jsonl"
qr add codex nullid-credit 1800080000
check 'null limit_id with fractional seconds still reminds' 'qr due | grep -Eq "nullid-credit.*may be needed"'
export MEGAVIBE_CODEX_HOME="$T/codex"
mkdir -p "$T/cwd-home"
check 'empty MEGAVIBE_HOME uses the default home, not cwd' '(cd "$T/cwd-home" && MEGAVIBE_HOME= MEGAVIBE_QUOTA_DIR= qr add codex empty-home 1800090000) && [ -z "$(ls -A "$T/cwd-home")" ] && [ -n "$(ls "$HOME/.megavibe/personal/quota-resets")" ]'
check 'CDPATH does not break the wrapper' '(cd "$REPO" && CDPATH=. bash scripts/quota-resets.sh --help >/dev/null)'

# Tick integration uses only stub helpers, no authentication/network or real homes.
mkdir -p "$T/tick-scripts"
cp "$REPO/scripts/tick.sh" "$REPO/scripts/quota-resets.sh" "$REPO/scripts/quota-resets.py" "$T/tick-scripts/"
cat > "$T/tick-scripts/claude-auth-check.sh" <<'SH'
#!/bin/sh
echo 'claude-auth: fixture OK'
SH
for helper in usage-route.sh amass-gate.sh sessions.sh; do printf '#!/bin/sh\nexit 0\n' > "$T/tick-scripts/$helper"; done
export MEGAVIBE_QUOTA_DIR="$T/tick-ledger" MEGAVIBE_TICK_CONF="$T/no-conf"
export TICK_REPOS='' TICK_LINEAR=0
qr add codex tick-credit 1800003600
bash "$T/tick-scripts/tick.sh" --no-mark > "$T/tick"
check 'dry tick surfaces action without receipt' 'grep -Eq "NEEDS ACTION" "$T/tick" && grep -Eq tick-credit "$T/tick" && qr due --peek | grep -Eq tick-credit'
bash "$T/tick-scripts/tick.sh" > "$T/tick"
check 'tick marks and relays user-only action' 'grep -Eq "USER ACTION ONLY.*tick-credit" "$T/tick" && [ -z "$(qr due)" ]'
bash "$T/tick-scripts/tick.sh" > "$T/tick"
check 'second tick has only existing no-watch action' 'grep -Eq "nothing to watch" "$T/tick" && ! grep -Eq quota-reset "$T/tick"'
MEGAVIBE_QUOTA_DIR="$HOME/tilde-ledger" qr add codex tilde-credit 1800003600
MEGAVIBE_QUOTA_DIR='~/tilde-ledger' bash "$T/tick-scripts/tick.sh" --name tilde --no-mark > "$T/tick"
check 'quoted ~ ledger path is not skipped by tick' 'grep -Eq "USER ACTION ONLY.*tilde-credit" "$T/tick"'

# Broken watch-window state must not turn scheduled reminders into previews.
# A directory exercises the unreadable-file path even when tests run as root.
for damage in corrupt unreadable; do
  export MEGAVIBE_QUOTA_DIR="$T/tick-$damage" NOTIFY_LOG="$T/notified-$damage"
  qr add codex repeat-credit 1800001800
  if [ "$damage" = corrupt ]; then
    printf 'broken\n' > "$MEGAVIBE_HOME/tick/$damage.last"
  else
    mkdir -p "$MEGAVIBE_HOME/tick/$damage.pending"
  fi
  for diagnostic in --no-mark --since; do
    args=("$diagnostic")
    [ "$diagnostic" != --since ] || args+=(1799997600)
    MEGAVIBE_QUOTA_NOTIFY=1 bash "$T/tick-scripts/tick.sh" --name "$damage" "${args[@]}" > "$T/tick"
    check "$damage $diagnostic previews without receipt or notification" 'grep -Eq "USER ACTION ONLY.*repeat-credit" "$T/tick" && qr list | jq -e ".credits[0].reminded == []" >/dev/null && [ ! -e "$NOTIFY_LOG" ]'
  done
  MEGAVIBE_QUOTA_NOTIFY=1 bash "$T/tick-scripts/tick.sh" --name "$damage" > "$T/tick"
  check "$damage scheduled tick delivers and records reminder" 'grep -Eq "INCOMPLETE" "$T/tick" && grep -Eq "USER ACTION ONLY.*repeat-credit" "$T/tick" && qr list | jq -e ".credits[0].reminded | index(\"expiry\") != null" >/dev/null && [ "$(wc -l < "$NOTIFY_LOG" | tr -d " ")" = 1 ]'
  MEGAVIBE_NOW=1800000600 MEGAVIBE_QUOTA_NOTIFY=1 bash "$T/tick-scripts/tick.sh" --name "$damage" > "$T/tick"
  check "$damage next scheduled tick does not repeat reminder or notification" 'grep -Eq "INCOMPLETE" "$T/tick" && ! grep -Eq "^! quota-reset:" "$T/tick" && [ "$(wc -l < "$NOTIFY_LOG" | tr -d " ")" = 1 ]'
  if [ "$damage" = corrupt ]; then
    check 'corrupt window remains untouched' '[ "$(cat "$MEGAVIBE_HOME/tick/$damage.last")" = broken ] && [ ! -e "$MEGAVIBE_HOME/tick/$damage.pending" ]'
  else
    check 'unreadable window remains untouched' '[ -d "$MEGAVIBE_HOME/tick/$damage.pending" ] && [ ! -e "$MEGAVIBE_HOME/tick/$damage.last" ]'
  fi
done
# A helper can deliver stdout and then fail to save a receipt. Tick must keep
# that delivery as well as reporting failure; some receipts may already exist.
cat > "$T/tick-scripts/quota-resets.sh" <<'SH'
#!/bin/sh
echo '! quota-reset: USER ACTION ONLY: credit-1 expires within 60 minutes; review it yourself.'
exit 2
SH
bash "$T/tick-scripts/tick.sh" > "$T/tick"
check 'tick retains reminder output on helper failure' 'grep -Eq "USER ACTION ONLY.*credit-1" "$T/tick" && grep -Eq "INCOMPLETE" "$T/tick" && grep -Eq "reminder check failed" "$T/tick"'
export MEGAVIBE_QUOTA_DIR="$T/no-ledger"
bash "$T/tick-scripts/tick.sh" > "$T/tick"
check 'normal tick unchanged' 'grep -Eq "nothing to watch" "$T/tick" && ! grep -Eq quota-reset "$T/tick" && [ ! -e "$MEGAVIBE_QUOTA_DIR" ]'
check 'no provider CLI or network ever invoked' '[ ! -e "$QUOTA_TRIPWIRE" ]'
cat > "$T/early.py" <<'PY'
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("qr", sys.argv[1])
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
reset = 1800600000
def row(offset, used, provider="claude"):
    return dict(provider=provider, observed_at=reset - 604800 + offset, used_percent=used, resets_at=reset)
assert q.epoch_rows([row(300, 99), row(400, 3)], "weekly")[1]["used_percent"] == 3, "carried value became the peak"
assert q.epoch_rows([row(300, 99)], "weekly")[1] is None
assert q.epoch_rows([row(300, 4)], "weekly")[1]["used_percent"] == 4
assert q.epoch_rows([row(601, 9)], "weekly")[1]["used_percent"] == 9
assert q.epoch_rows([row(300, 9, "codex")], "weekly")[1]["used_percent"] == 9
# A dropped reading moves neither the reset time nor the newest reading.
later = dict(row(300, 99), resets_at=reset + 120)
group, peak, anchor = q.epoch_rows([row(200, 3), later, row(400, 2)], "weekly")
assert peak["used_percent"] == 3 and anchor["resets_at"] == reset and later not in group
PY
check 'an early-window carried weekly reading never sets the peak' 'python3 "$T/early.py" "$REPO/scripts/quota-resets.py"'
printf 'quota-resets: %s passed, 0 failed\n' "$PASS"
