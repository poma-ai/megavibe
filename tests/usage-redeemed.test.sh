#!/bin/bash
# Redemption marks (`megavibe usage redeemed`, usage-route.sh redeemed): a redeemed reset credit sets the weekly use
# back down but keeps the reset time. With a mark the router reads the use since it from sessions that have refreshed
# since the credit (a session seen before the mark counts again from its first reading below its last value before
# the mark, or its first changed reading more than 15 minutes after it), and the forecast splits the window at it.
# Without a mark: no change.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/usage-redeemed.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" MEGAVIBE_USAGE_FILE="$T/usage.jsonl" MEGAVIBE_USAGE_STATE="$T/state.json" MEGAVIBE_USAGE_MARKS="$T/marks.jsonl"
mkdir -p "$HOME"
R="$REPO/scripts/usage-route.sh"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
fld() { printf '%s' "$1" | cut -d'|' -f"$2"; }
used() { fld "$(bash "$R" status --peek)" 2; }

# A mark records a credit, not its resulting balance; unchanged old readings
# cannot establish either usage or freshness. All epochs here are artificial.
export MEGAVIBE_NOW=2000000040 MEGAVIBE_CODEX_HOME="$T/empty-codex"
printf '%s\n' '{"t":1999978439,"sid":"a","sd":{"p":99,"r":2000302440}}' > "$MEGAVIBE_USAGE_FILE"
printf '%s\n' '{"t":1999998240,"st":{"a":99}}' > "$MEGAVIBE_USAGE_MARKS"
for scenario in mark-only unchanged; do
  if [ "$scenario" = unchanged ]; then
    printf '%s\n' '{"t":2000000040,"sid":"a","sd":{"p":99,"r":2000302440}}' >> "$MEGAVIBE_USAGE_FILE"
  fi
  fc=$(bash "$R" forecast)
  check "$scenario: no accepted reading means unknown usage and no budget" '[ -z "$(fld "$fc" 2)" ] && [ -z "$(fld "$fc" 9)" ] && [ -z "$(fld "$fc" 11)" ] && [ "$(fld "$fc" 13)" = unavailable ]'
  check "$scenario: balance never recommends unknown capacity" '[ "$(bash "$R" balance)" = "-|" ]'
done
printf '%s\n' '{"t":2000000040,"sid":"a","sd":{"p":25,"r":2000302440}}' >> "$MEGAVIBE_USAGE_FILE"
fc=$(bash "$R" forecast)
check 'accepted partial-credit reading supplies the actual fresh budget' '[ "$(fld "$fc" 2)" = 25 ] && [ "$(fld "$fc" 9)" = 70 ] && [ "$(fld "$fc" 13)" = fresh ]'
check 'balance still recommends accepted fresh capacity' '[ "$(bash "$R" balance | cut -d"|" -f1)" = claude ]'
# A later rejected reading must not freshen an accepted reading that has aged out.
printf '%s\n' '{"t":1999998240,"st":{"a":99,"b":99}}' > "$MEGAVIBE_USAGE_MARKS"
printf '%s\n' '{"t":2000021641,"sid":"b","sd":{"p":99,"r":2000302440}}' >> "$MEGAVIBE_USAGE_FILE"
MEGAVIBE_NOW=2000021641 bash "$R" forecast > "$T/aged-forecast"
fc=$(cat "$T/aged-forecast")
check 'accepted post-credit reading must also be fresh' '[ -z "$(fld "$fc" 9)" ] && [ "$(fld "$fc" 13)" = unavailable ]'
rm -f "$MEGAVIBE_USAGE_FILE" "$MEGAVIBE_USAGE_MARKS"

# --- the command
export MEGAVIBE_NOW=1900000000
out=$(bash "$R" redeemed)
check 'redeemed records the current time (no history: no sessions)' '[ "$(cat "$MEGAVIBE_USAGE_MARKS")" = "{\"t\":1900000000,\"st\":{}}" ] && printf "%s" "$out" | grep -q "^claude redemption recorded"'
bash "$R" redeemed 1899990000 >/dev/null
check 'a given time is appended, nothing rewritten' '[ "$(wc -l < "$MEGAVIBE_USAGE_MARKS" | tr -d " ")" = 2 ] && head -n 1 "$MEGAVIBE_USAGE_MARKS" | grep -qx "{\"t\":1900000000,\"st\":{}}"'
rc=0; bash "$R" redeemed 12ab 2>/dev/null || rc=$?
check 'a time that is not epoch seconds is refused' '[ "$rc" = 2 ]'
rc=0; bash "$R" redeemed 1900003600 2>/dev/null || rc=$?
check 'a time in the future is refused' '[ "$rc" = 2 ]'
rc=0; bash "$R" redeemed 1899000000 2>/dev/null || rc=$?
check 'a time older than 7 days is refused' '[ "$rc" = 2 ]'
check 'refusals wrote nothing' '[ "$(wc -l < "$MEGAVIBE_USAGE_MARKS" | tr -d " ")" = 2 ]'
rm -f "$MEGAVIBE_USAGE_MARKS"
MEGAVIBE_ROUTER_PROVIDER=codex MEGAVIBE_USAGE_MARKS="$T/codex-marks.jsonl" bash "$R" redeemed >/dev/null
check 'codex marks go to the codex file' '[ -s "$T/codex-marks.jsonl" ] && [ ! -e "$MEGAVIBE_USAGE_MARKS" ]'
MEGAVIBE_USAGE_MARKS= MEGAVIBE_ROUTER_PROVIDER=codex bash "$R" redeemed >/dev/null
check 'default marks file is per provider' '[ -s "$MEGAVIBE_HOME/usage/codex-redeemed.jsonl" ] && [ ! -e "$MEGAVIBE_HOME/usage/claude-redeemed.jsonl" ]'

# --- synthetic window: reset at NOW+200000, the credit 60 minutes ago
NOW=1793109600; RS=$((NOW + 200000)); export MEGAVIBE_NOW=$NOW
# rows MINUTES_AGO:USED:SESSION ...
rows() { local x m v s; for x in "$@"; do m=${x%%:*}; v=${x#*:}; s=${v#*:}; v=${v%%:*}; printf '{"t":%s,"sid":"%s","sd":{"p":%s,"r":%s}}\n' "$((NOW - m * 60))" "$s" "$v" "$RS"; done; }
pre=(400:90:a 300:93:b 120:97:a 90:98:b 70:96:c)
# after the credit: a sees it at once; b answers once more from before the credit (in flight, 98), then sees it; c sleeps
# through it and re-renders its old 96 (also more than 15 minutes later); d starts after the credit
post=(59:0:a 58:98:b 50:1:a 40:96:c 30:2:b 20:3:d 10:96:c 0:5:a)
rows "${pre[@]}" "${post[@]}" > "$MEGAVIBE_USAGE_FILE"
statefile() { printf '{"band":"over","since":%s,"pend":0,"calm":0,"mx":{"fh":null,"sd":{"r":%s,"p":98}}}\n' "$((NOW - 7200))" "$RS" > "$MEGAVIBE_USAGE_STATE"; }
statefile; rm -f "$MEGAVIBE_USAGE_MARKS"
st0=$(bash "$R" status --peek); fc0=$(bash "$R" forecast)
: > "$MEGAVIBE_USAGE_MARKS"
check 'no mark: an empty marks file changes nothing' '[ "$(bash "$R" status --peek)" = "$st0" ] && [ "$(bash "$R" forecast)" = "$fc0" ]'
check 'no mark: the old peak stands (as before)' '[ "$(fld "$st0" 2)" = 98 ]'
rows "${pre[@]}" > "$T/pre.jsonl"; cp "$T/pre.jsonl" "$MEGAVIBE_USAGE_FILE"
bash "$R" redeemed "$((NOW - 3600))" >/dev/null
check 'the command records each session'"'"'s last value before the mark' 'jq -e ".t == $((NOW - 3600)) and .st == {a: 97, b: 98, c: 96} and .pk == 98" "$MEGAVIBE_USAGE_MARKS" >/dev/null'
rows "${pre[@]}" "${post[@]}" > "$MEGAVIBE_USAGE_FILE"
check 'mark: used is the highest reading of refreshed sessions (in-flight 98 and re-rendered 96 ignored)' '[ "$(used)" = 5 ]'
fc=$(bash "$R" forecast)
check 'mark: the forecast projects from the new level (5 + pace x hours left)' '[ "$(fld "$fc" 2)" = 5 ] && awk -v f="$(fld "$fc" 4)" -v p="$(fld "$fc" 3)" "BEGIN { e = 5 + p * 200000 / 3600; exit !(f > e - 0.2 && f < e + 0.2) }"'
bash "$R" status >/dev/null
check 'state records the mark and when each session refreshed' 'jq -e ".mx.sd.mk == $((NOW - 3600)) and .mx.sd.p == 5 and .mx.sd.fl == {a: $((NOW - 59 * 60)), b: $((NOW - 30 * 60)), d: $((NOW - 20 * 60))}" "$MEGAVIBE_USAGE_STATE" >/dev/null'
# a later call never lets a refreshed session'"'"'s earlier in-flight answer back in
rows 120:98:a 59:99:a 50:0:a 0:5:a > "$T/inflight.jsonl"
printf '{"t":%s,"st":{"a":98}}\n' "$((NOW - 3600))" > "$T/inflight-marks.jsonl"
two=$(for i in 1 2; do MEGAVIBE_USAGE_FILE="$T/inflight.jsonl" MEGAVIBE_USAGE_MARKS="$T/inflight-marks.jsonl" MEGAVIBE_USAGE_STATE="$T/inflight-state.json" bash "$R" status >/dev/null; MEGAVIBE_USAGE_FILE="$T/inflight.jsonl" MEGAVIBE_USAGE_MARKS="$T/inflight-marks.jsonl" MEGAVIBE_USAGE_STATE="$T/inflight-state.json" bash "$R" status --peek | cut -d'|' -f2; done | tr '\n' ' ')
check 'consecutive state-writing calls keep the in-flight 99 out' '[ "$two" = "5 5 " ]'
# later, with only the newest rows: c still re-renders 96; b climbs back past its old value, which counts because the
# state remembers that b refreshed
rows 3:96:c 2:97:b 1:99:b > "$MEGAVIBE_USAGE_FILE"
check 'a refreshed session climbing back past its old value counts; a sleeper still does not' '[ "$(used)" = 99 ]'
rows 1:96:c 0:6:a > "$MEGAVIBE_USAGE_FILE"
check 'a session re-rendering its old value hours later is no use' '[ "$(used)" = 6 ]'
# a sleeper at a level below the new one wakes to a real reading more than 15 minutes later: it counts
rows "${pre[@]}" 59:0:a 50:1:a > "$MEGAVIBE_USAGE_FILE"; rm -f "$MEGAVIBE_USAGE_STATE"
printf '{"t":%s,"st":{"a":97,"z":20}}\n' "$((NOW - 3600))" > "$MEGAVIBE_USAGE_MARKS"
rows "${pre[@]}" 59:0:a 50:1:a 5:36:z > "$MEGAVIBE_USAGE_FILE"
check 'a sleeper below the new level counts from its first changed reading after 15 minutes' '[ "$(used)" = 36 ]'
rows "${pre[@]}" 59:0:a 55:36:z > "$MEGAVIBE_USAGE_FILE"
check 'but not within 15 minutes of the mark (an answer could still be in flight)' '[ "$(used)" = 0 ]'
# a mark outside the window (before it began) is not honoured
statefile; rows "${pre[@]}" "${post[@]}" > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":97,"b":98,"c":96}}\n' "$((RS - 604800 - 60))" > "$MEGAVIBE_USAGE_MARKS"
check 'a mark from the previous window is ignored' '[ "$(used)" = 98 ]'
# several marks for one credit (sessions noticing it one after another) are one: earliest time, earliest last-values
rm -f "$MEGAVIBE_USAGE_STATE"
printf '{"t":%s,"st":{"a":97,"b":98,"c":96}}\n{"t":%s,"st":{"a":0,"c":96}}\n' "$((NOW - 3600))" "$((NOW - 3000))" > "$MEGAVIBE_USAGE_MARKS"
bash "$R" status >/dev/null
check 'marks within two hours are one credit' 'jq -e ".mx.sd.mk == $((NOW - 3600)) and .mx.sd.p == 5" "$MEGAVIBE_USAGE_STATE" >/dev/null'
# two credits in one window: sessions stale from before the first never count after the second either
rm -f "$MEGAVIBE_USAGE_STATE"
rows 600:98:a 600:98:c 590:0:a 300:30:a 100:60:a 61:60:b 59:0:a 58:98:c 40:60:b 30:2:a 0:3:a > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":98,"c":98}}\n' "$((NOW - 595 * 60))" > "$MEGAVIBE_USAGE_MARKS"
rows 600:98:a 600:98:c 590:0:a 300:30:a 100:60:a 61:60:b > "$MEGAVIBE_USAGE_FILE"
bash "$R" redeemed "$((NOW - 3600))" >/dev/null
rows 600:98:a 600:98:c 590:0:a 300:30:a 100:60:a 61:60:b 59:0:a 58:98:c 40:60:b 30:2:a 0:3:a > "$MEGAVIBE_USAGE_FILE"
check 'second credit: stale sessions from either credit are no use' '[ "$(used)" = 3 ]'
check 'second credit: the forecast reads the same level' '[ "$(fld "$(bash "$R" forecast)" 2)" = 3 ]'

# a mark written at the time of a reading still knows a session whose only reading is in that same second
rm -f "$MEGAVIBE_USAGE_STATE"
printf '{"t":%s,"sid":"a","sd":{"p":98,"r":%s}}\n{"t":%s,"sid":"b","sd":{"p":98,"r":%s}}\n{"t":%s,"sid":"a","sd":{"p":0,"r":%s}}\n' "$((NOW - 600))" "$RS" "$((NOW - 590))" "$RS" "$((NOW - 590))" "$RS" > "$MEGAVIBE_USAGE_FILE"
: > "$MEGAVIBE_USAGE_MARKS"; bash "$R" redeemed "$((NOW - 590))" >/dev/null
printf '{"t":%s,"sid":"b","sd":{"p":98,"r":%s}}\n{"t":%s,"sid":"a","sd":{"p":1,"r":%s}}\n' "$((NOW - 589))" "$RS" "$((NOW - 588))" "$RS" >> "$MEGAVIBE_USAGE_FILE"
check 'same-second reading of another session is in the mark: its stale value is no use' 'jq -e ".st.b == 98 and .st.a == 98" "$MEGAVIBE_USAGE_MARKS" >/dev/null && [ "$(used)" = 1 ]'
# a later mark for the same credit does not make sessions first seen after the credit stale
rm -f "$MEGAVIBE_USAGE_STATE"
rows 120:98:a 50:20:new 40:20:new > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":98}}\n{"t":%s,"st":{"a":0,"new":20}}\n' "$((NOW - 3600))" "$((NOW - 1800))" > "$MEGAVIBE_USAGE_MARKS"
check 'a second mark of the same credit keeps a new session counted' '[ "$(used)" = 20 ]'
# the evidence that a session refreshed stays in view for hours (it fell, then sits at its old value)
rm -f "$MEGAVIBE_USAGE_STATE"
{ rows 300:98:a 299:20:z 298:0:z; for i in $(seq 290 -4 0); do rows "$i:20:z"; done; } > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":98,"z":20}}\n' "$((NOW - 18000 + 60))" > "$MEGAVIBE_USAGE_MARKS"
check 'a session that fell and then sits at its old value counts hours later' '[ "$(used)" = 20 ]'
# a read with no live row keeps the mark and the refresh times in the state
rm -f "$MEGAVIBE_USAGE_STATE"
rows 120:98:a 50:0:a 40:3:a > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":98}}\n' "$((NOW - 3600))" > "$MEGAVIBE_USAGE_MARKS"
bash "$R" status >/dev/null
printf '{"t":%s,"sid":"a","sd":{"p":50,"r":%s}}\n' "$((NOW - 60))" "$((RS - 604800))" > "$MEGAVIBE_USAGE_FILE"
bash "$R" status >/dev/null
check 'a read without live rows keeps the mark and refresh times' 'jq -e ".mx.sd.mk == $((NOW - 3600)) and .mx.sd.fl.a == $((NOW - 50 * 60))" "$MEGAVIBE_USAGE_STATE" >/dev/null'

# a partial credit (74 -> 25) with no use after it: the new level is not use, so the pace is 0 and the forecast stays 25
rm -f "$MEGAVIBE_USAGE_STATE"
{ for i in $(seq 1500 -30 121); do rows "$i:74:a"; done; for i in $(seq 119 -10 0); do rows "$i:25:a"; done; } > "$MEGAVIBE_USAGE_FILE"
printf '{"t":%s,"st":{"a":74}}\n' "$((NOW - 7200))" > "$MEGAVIBE_USAGE_MARKS"
fp=$(bash "$R" forecast)
check 'partial credit with no use after it: pace 0, forecast 25' '[ "$(fld "$fp" 2)" = 25 ] && [ "$(fld "$fp" 3)" = 0 ] && [ "$(fld "$fp" 4)" = 25 ]'

# sprint burst and window-average fallback count from the mark, with the same rule
RS0=$RS; RS=$((NOW + 7200))
rows 120:96:a 62:98:b 58:0:a 57:98:b 30:1:a 0:2:a > "$MEGAVIBE_USAGE_FILE"; rm -f "$MEGAVIBE_USAGE_STATE"
printf '{"t":%s,"st":{"a":96,"b":98}}\n' "$((NOW - 3600))" > "$MEGAVIBE_USAGE_MARKS"
sp=$(bash "$R" sprint)
check 'sprint: an in-flight old-level row after the mark is no burst' 'awk -v f="$(fld "$sp" 5)" "BEGIN { exit !(f < 20) }"'
RS=$RS0
{ rows 31:98:a; for i in $(seq 0 59); do printf '{"t":%s,"sid":"a","sd":{"p":%s,"r":%s}}\n' "$((NOW - 1800 + i * 30))" "$((i / 12))" "$RS"; done; } > "$MEGAVIBE_USAGE_FILE"; rm -f "$MEGAVIBE_USAGE_STATE"
printf '{"t":%s,"st":{"a":98}}\n' "$((NOW - 1860))" > "$MEGAVIBE_USAGE_MARKS"
fcw=$(bash "$R" forecast)
check 'elapsed-window pace counts from the mark' '[ "$(fld "$fcw" 7)" = elapsed-window ] && awk -v p="$(fld "$fcw" 3)" "BEGIN { exit !(p > 1) }"'

# --- Codex: rows are the sessions' own answers (rollouts), counted as they are; the mark records the peak
CH="$T/codexhome"; mkdir -p "$CH/sessions/2026/12/05"
for x in 4000:98 3500:0 3000:1 2000:2 1000:3 0:5; do
  ts=$((NOW - ${x%%:*})); f="$CH/sessions/2026/12/05/rollout-$ts.jsonl"
  printf '{"timestamp":"%s","payload":{"rate_limits":{"primary":{"window_minutes":10080,"used_percent":%s,"resets_at":%s}}}}\n' "$(date -u -r "$ts" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$ts" +%Y-%m-%dT%H:%M:%SZ)" "${x##*:}" "$RS" > "$f"
  rt=$(( $(date +%s) - ${x%%:*} ))   # the rollout scan picks files by their real modification time
  touch -t "$(date -r "$rt" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$rt" +%Y%m%d%H%M.%S)" "$f"
done
cx() { MEGAVIBE_ROUTER_PROVIDER=codex MEGAVIBE_CODEX_HOME="$CH" MEGAVIBE_CODEX_STATE="$T/codex-state.json" MEGAVIBE_USAGE_MARKS="$T/codex-m.jsonl" bash "$R" "$@"; }
check 'codex, no mark: the old peak stands' '[ "$(cx codex --peek | cut -d"|" -f4)" = "7d 98% used, resets in 2d" ]'
cx redeemed "$((NOW - 3600))" >/dev/null
check 'codex mark records the peak from the rollouts' 'jq -e ".pk == 98 and .st == {}" "$T/codex-m.jsonl" >/dev/null'
check 'codex: used since the mark' '[ "$(cx codex --peek | cut -d"|" -f4)" = "7d 5% used, resets in 2d" ]'

# --- a generated trace (tests/usage-two-credits-gen.py, seeded, artificial epoch): two credits in one window (79 -> 31, then
# 92 -> 0), answers in flight after each, a session re-rendering its old value after each, and a session last seen before
# the first credit that wakes after the second. Constants below come from `usage-two-credits-gen.py --summary`.
check 'trace: the fixture is what the generator prints' 'python3 -I "$REPO/tests/usage-two-credits-gen.py" | cmp -s - "$REPO/tests/fixtures/usage-two-credits.jsonl"'
cp "$REPO/tests/fixtures/usage-two-credits.jsonl" "$MEGAVIBE_USAGE_FILE"
export MEGAVIBE_NOW=2099855979; M1=2099698834; M2=2099845179
printf '{"band":"over","since":2099839000,"pend":0,"calm":0,"mx":{"fh":null,"sd":{"r":2100000000,"p":92}}}\n' > "$MEGAVIBE_USAGE_STATE"; rm -f "$MEGAVIBE_USAGE_MARKS"
check 'trace, no mark: the remembered peak stands (as before)' '[ "$(used)" = 92 ]'
jq -c "select(.t < $M1)" "$REPO/tests/fixtures/usage-two-credits.jsonl" > "$MEGAVIBE_USAGE_FILE"; MEGAVIBE_NOW=$M1 bash "$R" redeemed "$M1" >/dev/null
jq -c "select(.t < $M2)" "$REPO/tests/fixtures/usage-two-credits.jsonl" > "$MEGAVIBE_USAGE_FILE"; MEGAVIBE_NOW=$M2 bash "$R" redeemed "$M2" >/dev/null
cp "$REPO/tests/fixtures/usage-two-credits.jsonl" "$MEGAVIBE_USAGE_FILE"
check 'trace, both marks recorded by the command: used is the current 12' '[ "$(used)" = 12 ] && [ "$(fld "$(bash "$R" forecast)" 2)" = 12 ]'
# replay: at every row after the second credit the used percent never exceeds the highest real reading so far
# (state written at every step, as the advisory hook and launches do, from the remembered peak before the credit)
printf '{"band":"over","since":2099839000,"pend":0,"calm":0,"mx":{"fh":null,"sd":{"r":2100000000,"p":92}}}\n' > "$T/replay-state.json"
first_accepted=$(jq -s --argjson mark "$M2" '[.[] | select(.t > $mark and .sd.p <= 12) | .t] | min' "$REPO/tests/fixtures/usage-two-credits.jsonl")
ok=1; for t in $(jq -r "select(.t > $M2) | .t" "$REPO/tests/fixtures/usage-two-credits.jsonl" | awk 'NR % 3 == 1'); do
  jq -c "select(.t <= $t)" "$REPO/tests/fixtures/usage-two-credits.jsonl" > "$T/replay.jsonl"
  MEGAVIBE_NOW=$t MEGAVIBE_USAGE_FILE="$T/replay.jsonl" MEGAVIBE_USAGE_STATE="$T/replay-state.json" bash "$R" status >/dev/null
  u=$(MEGAVIBE_NOW=$t MEGAVIBE_USAGE_FILE="$T/replay.jsonl" MEGAVIBE_USAGE_STATE="$T/replay-state.json" bash "$R" status --peek | cut -d'|' -f2)
  if [ "$t" -lt "$first_accepted" ]; then
    [ -z "$u" ] || { ok=0; echo "  before an accepted reading, usage must be unknown"; }
  else
    [ "${u:-99}" -le 12 ] || { ok=0; echo "  at $t used $u"; }
  fi
done
check 'trace replay with state written at every step: no stale or in-flight reading lifts used after the credit' '[ "$ok" = 1 ]'
fc=$(bash "$R" forecast)
check 'trace: the forecast is a plausible number' 'awk -v f="$(fld "$fc" 4)" "BEGIN { exit !(f > 12 && f < 200) }"'

# --- from the status line to the mark: two sessions showing the same value a second apart both get a row, so the
# mark knows both, and the second one re-rendering its cached old value after the credit is no use
unset MEGAVIBE_NOW
SLU="$MEGAVIBE_HOME/usage/claude.jsonl"; rm -f "$SLU" "$MEGAVIBE_USAGE_MARKS" "$MEGAVIBE_USAGE_STATE"
cp "$R" "$MEGAVIBE_HOME/scripts/usage-route.sh" 2>/dev/null || { mkdir -p "$MEGAVIBE_HOME/scripts"; cp "$R" "$MEGAVIBE_HOME/scripts/usage-route.sh"; }
RN=$(( $(date +%s) + 200000 )); FHR=$(( $(date +%s) + 3600 ))
sl() { printf '{"session_id":"%s-0000-0000-0000-000000000000","model":{"id":"m","display_name":"M"},"rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s},"five_hour":{"used_percentage":1,"resets_at":%s}}}' "$1" "$2" "$RN" "$FHR" | bash "$REPO/template/statusline.sh" >/dev/null; }
sl aaaaaaaa 98; sl bbbbbbbb 98
check 'status line: a second session with the same value still gets its own row' '[ "$(jq -r .sid "$SLU" | sort -u | tr "\n" " ")" = "aaaaaaaa-000 bbbbbbbb-000 " ]'
sl bbbbbbbb 98
check 'status line: an unchanged reading of a session within five minutes adds no row' '[ "$(wc -l < "$SLU" | tr -d " ")" = 2 ]'
sleep 1; MEGAVIBE_USAGE_FILE="$SLU" bash "$R" redeemed >/dev/null; sleep 1
check 'the mark records both sessions' 'jq -e ".st == {\"aaaaaaaa-000\": 98, \"bbbbbbbb-000\": 98}" "$MEGAVIBE_USAGE_MARKS" >/dev/null'
sl aaaaaaaa 0; sl bbbbbbbb 98; sl aaaaaaaa 1
check 'after the credit the stale session is no use' '[ "$(MEGAVIBE_USAGE_FILE="$SLU" bash "$R" status --peek | cut -d"|" -f2)" = 1 ]'

# --- generated traces: accepted use against the true level, unmarked use against the retained peak,
# and origin/main compatibility where its shorter tail retains that peak; PROPERTY_TRACES sets how many
MAINR=""; git -C "$REPO" show origin/main:scripts/usage-route.sh > "$T/main-router.sh" 2>/dev/null && MAINR="$T/main-router.sh"
pr=0; python3 "$REPO/tests/usage-redeemed-property.py" "$R" "${MAINR:--}" "${PROPERTY_TRACES:-3}" > "$T/property.out" 2>&1 || pr=$?
check "generated traces: $(tail -n 1 "$T/property.out")" '[ "$pr" = 0 ]'

# --- a stale value logged in the first minutes of the week is not the peak before a credit
export MEGAVIBE_NOW=1793109600; RS2=$((MEGAVIBE_NOW + 200000)); START=$((RS2 - 604800))
printf '{"t":%s,"sid":"z","sd":{"p":100,"r":%s}}\n{"t":%s,"sid":"a","sd":{"p":20,"r":%s}}\n' \
  "$((START + 60))" "$RS2" "$((MEGAVIBE_NOW - 600))" "$RS2" > "$T/early.jsonl"
MEGAVIBE_USAGE_FILE="$T/early.jsonl" MEGAVIBE_USAGE_MARKS="$T/early-marks.jsonl" bash "$R" redeemed >/dev/null
check 'an early-window reading is no peak, but stays that session'"'"'s old value' 'jq -e ".pk == 20 and .st == {a: 20, z: 100}" "$T/early-marks.jsonl" >/dev/null'
printf '{"t":%s,"sid":"z","sd":{"p":100,"r":%s}}\n{"t":%s,"sid":"a","sd":{"p":2,"r":%s}}\n' \
  "$((MEGAVIBE_NOW + 60))" "$RS2" "$((MEGAVIBE_NOW + 120))" "$RS2" >> "$T/early.jsonl"
after=$(MEGAVIBE_NOW=$((MEGAVIBE_NOW + 180)) MEGAVIBE_USAGE_FILE="$T/early.jsonl" MEGAVIBE_USAGE_MARKS="$T/early-marks.jsonl" MEGAVIBE_USAGE_STATE="$T/early-state.json" bash "$R" status --peek | cut -d'|' -f2)
check "the repeated old value does not count after the credit (used $after)" '[ "$after" = 2 ]'
unset MEGAVIBE_NOW

# --- the launcher command, from an installed copy
M="$T/mv"; mkdir -p "$M/scripts"; cp "$REPO/megavibe" "$M/megavibe"; cp "$R" "$M/scripts/usage-route.sh"
unset MEGAVIBE_NOW
lrc=0; MEGAVIBE_USAGE_MARKS= HOME="$T/home2" MEGAVIBE_HOME="$M" /bin/bash "$M/megavibe" usage redeemed claude >/dev/null 2>&1 || lrc=$?
check 'megavibe usage redeemed claude records a mark now' '[ "$lrc" = 0 ] && jq -e ".t > 0" "$M/usage/claude-redeemed.jsonl" >/dev/null'
lrc=0; MEGAVIBE_USAGE_MARKS= HOME="$T/home2" MEGAVIBE_HOME="$M" /bin/bash "$M/megavibe" usage redeemed claude 00:00 >/dev/null 2>&1 || lrc=$?
check 'HH:MM is read as today, local time' '[ "$lrc" = 0 ] && [ "$(tail -n 1 "$M/usage/claude-redeemed.jsonl" | jq .t)" = "$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y-%m-%d) 00:00:00" +%s 2>/dev/null || date -d "$(date +%Y-%m-%d) 00:00" +%s)" ]'
lrc=0; MEGAVIBE_USAGE_MARKS= HOME="$T/home2" MEGAVIBE_HOME="$M" /bin/bash "$M/megavibe" usage redeemed gemini >/dev/null 2>&1 || lrc=$?
check 'an unknown provider is a usage error' '[ "$lrc" = 2 ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
