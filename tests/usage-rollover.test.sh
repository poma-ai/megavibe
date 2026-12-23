#!/bin/bash
# /bin/bash tests/usage-rollover.test.sh — fixtures only: scratch HOME, no network.
# A session can write an old weekly percent under the NEW reset time in the first moments of a week. Every output that reads
# the Claude history must then equal the output of the same history without that row: a weekly reading of 5 percent or more
# from the first 10 minutes of its window does not count, and every other reading does.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
ROUTE="${USAGE_ROUTE_UNDER_TEST:-$REPO/scripts/usage-route.sh}"
T=$(mktemp -d "${TMPDIR:-/tmp}/usage-rollover.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
W=2000000000; OLD=$W; NEW=$((W + 604800))   # the week changes at W
mkdir -p "$T/home" "$T/mv/usage" "$T/codex/sessions/x" "$T/quota"
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_QUOTA_DIR="$T/quota" MEGAVIBE_CODEX_HOME="$T/codex" MEGAVIBE_USER_SETTINGS="$T/settings.json"
export MEGAVIBE_USAGE_FILE="$T/mv/usage/claude.jsonl" MEGAVIBE_USAGE_STATE="$T/mv/usage/state.json" MEGAVIBE_CODEX_STATE="$T/mv/usage/codex-state.json"
unset MEGAVIBE_USAGE_TARGET MEGAVIBE_ROUTER_PROVIDER
rows() { local t s p r; while read -r t s p r; do [ -z "$t" ] || printf '{"t":%s,"sid":"%s","fh":{"p":null,"r":null},"sd":{"p":%s,"r":%s}}\n' "$((W + t))" "$s" "$p" "${r:-$NEW}"; done; }   # SECONDS_AFTER_CHANGE SESSION USED [RESET]
at() { MEGAVIBE_NOW=$((W + $1)) /bin/bash "$ROUTE" "${@:2}"; }                     # SECONDS_AFTER_CHANGE MODE...
used() { at "$1" forecast | cut -d'|' -f2; }
fresh() { rm -f "$MEGAVIBE_USAGE_STATE" "$MEGAVIBE_CODEX_STATE"; }
codex() { printf '{"timestamp":"%s","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s}}}}\n' "$(jq -nr --argjson t "$1" '$t | todateiso8601')" "$2" "$3"; }
all() { local m; for m in forecast sprint status status-pace pace claude band advisory pick balance; do printf '%s: %s\n' "$m" "$(at "$1" "$m" --peek)"; done; }

# ---- a change of week, times relative to it: session a ends the old week at 99, writes 25 five seconds into the new one,
# then 0; the others climb from 0.
rows > "$T/real.jsonl" <<ROWS
-3301 a 99 $OLD
-287 a 99 $OLD
5 a 25
44 a 0
491 a 0
789 a 1
1733 b 1
2698 c 1
2775 a 2
2784 d 1
2790 d 2
3090 c 2
5624 a 3
7864 d 4
9591 b 3
10408 a 5
11527 d 6
13366 e 7
16649 e 9
18983 a 10
21339 a 11
22757 d 10
26588 d 12
34369 a 13
41517 a 14
47832 a 16
66537 g 17
71233 a 18
78458 i 20
85684 i 21
90111 a 22
ROWS
grep -v '"p":25,' "$T/real.jsonl" > "$T/clean.jsonl"
check 'the fixture holds exactly one such row' '[ "$(($(wc -l < "$T/real.jsonl") - $(wc -l < "$T/clean.jsonl")))" = 1 ]'
for h in 1 3 6 12 24; do
  codex "$((W + h * 3600 - 60))" 30 "$((W + 400000))" > "$T/codex/sessions/x/rollout-1.jsonl"
  cp "$T/clean.jsonl" "$MEGAVIBE_USAGE_FILE"; fresh; want=$(all $((h * 3600)))
  cp "$T/real.jsonl" "$MEGAVIBE_USAGE_FILE"; fresh; got=$(all $((h * 3600)))
  check "$h h into the week: every output as without the old percent" '[ "$got" = "$want" ]'
done
check '12 h in: use, forecast and pick follow the genuine readings' '[ "$(at 43200 forecast | cut -d"|" -f2,4)" = "14|196" ] && [[ "$(at 43200 pick)" == *"Claude 14% used"* ]]'
cp "$T/clean.jsonl" "$MEGAVIBE_USAGE_FILE"
check 'a history without such a row: the lines of the router without the rule' '[ "$(at 43200 forecast; at 43200 status --peek)" = "claude|14|1.167|196|-101|0.52|elapsed-window|183.1|81|6.5|12.461538461538462|unreliable-early-window|fresh||missing
normal|14||561600|0|7d 14% used, resets in 6d" ]'

# only such readings so far: as with no reading of the new week, in every mode; nothing of them reaches the state file
rows <<<"-287 a 99 $OLD" > "$MEGAVIBE_USAGE_FILE"; fresh; want=$(all 300)
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
-287 a 99 $OLD
5 a 25
200 a 25
ROWS
check 'only such readings: every output as with no reading of the new week' '[ "$(all 300)" = "$want" ]'
check 'only such readings: a normal band and an unavailable budget, no failure' '[ "$(at 300 band)" = normal ] && [ "$(at 300 forecast)" = "claude|||||||||||unavailable|unavailable||missing" ]'
rows <<<"900 a 1" >> "$MEGAVIBE_USAGE_FILE"
for call in first second third; do check "$call band call after the next reading: 1 in the output and in the state" '[ "$(at 900 band)" = normal ] && [ "$(used 900)" = 1 ] && [ "$(jq -r .mx.sd.p "$MEGAVIBE_USAGE_STATE")" = 1 ]'; done
fresh

# ---- the limits: TIME USED RESET_SHIFT EXPECTED, with a reading of 1 at 700 s after each
while read -r t p shift want; do
  rows > "$MEGAVIBE_USAGE_FILE" <<<"$t a $p $((NEW + shift))"; rows <<<"700 a 1 $((NEW + shift))" >> "$MEGAVIBE_USAGE_FILE"
  check "a reading of $p at $t s, reset shifted by $shift s: used $want" '[ "$(used 800)" = "$want" ]'
done <<'CASES'
600 5 0 1
601 5 0 5
600 4 0 4
600 4.9 0 4.9
-180 99 0 1
-181 99 0 99
700 25 100 1
701 25 100 25
500 25 -100 1
501 25 -100 25
CASES
rows > "$MEGAVIBE_USAGE_FILE" <<<"5 a 25 $((NEW * 1000))"; rows <<<"700 a 1" >> "$MEGAVIBE_USAGE_FILE"
check 'a reset time in milliseconds: the same limit' '[ "$(used 800)" = 1 ]'
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
300 a 2
620 a 9
640 b 2
1500 b 30
1600 a 9
ROWS
check 'a genuine quick climb after minute 10 counts at once' '[ "$(used 630)" = 9 ] && [ "$(used 1700)" = 30 ]'
printf '{"t":%s,"sid":"a","fh":{"p":88,"r":%s},"sd":{"p":25,"r":%s}}\n' "$((W + 5))" "$((W + 9000))" "$NEW" > "$MEGAVIBE_USAGE_FILE"
check 'the five-hour reading of the same row still counts' '[ "$(at 60 forecast | cut -d"|" -f2,14)" = "|88" ]'

# ---- genuine use is not hidden: what the router without the rule says, from a saved peak and from readings after minute 10
state() { printf '{"band":"normal","since":0,"pend":0,"calm":0,"mx":{"fh":null,"sd":{"r":%s,"p":%s}}%s}\n' "$NEW" "$1" "${2:-}" > "$MEGAVIBE_USAGE_STATE"; }
stays() { local k; for k in first second; do at "$2" band > /dev/null; check "$1, $k call: $3" '[ "$(used '"$2"')" = '"$3"' ] && [ "$(jq -r .mx.sd.p "$MEGAVIBE_USAGE_STATE")" = '"$3"' ]'; done; fresh; }   # NAME TIME USED
rows <<<"7000 a 8" > "$MEGAVIBE_USAGE_FILE"; state 31
stays 'a saved peak from before' 7200 31
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
100 a 1
5000 a 100
5100 b 8
5200 c 9
ROWS
state 100 ",\"so\":[{\"s\":\"a\",\"p\":100,\"r\":$NEW,\"t\":$(((W + 100) * 1000))}]"
stays 'a reading of 100, a state file with unknown fields' 5300 100
many() { awk -v w="$W" -v r="$NEW" -v from="$1" 'BEGIN { for (i = 0; i < 4997; i++) printf "{\"t\":%d,\"sid\":\"s%d\",\"sd\":{\"p\":9,\"r\":%d}}\n", w + from + i, i % 20, r }'; }
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
1100 a 1
1400 b 12
1401 z 99 $OLD
1402 a 12
1403 a 6
ROWS
at 1403 band > /dev/null; many 1404 >> "$MEGAVIBE_USAGE_FILE"
stays 'a late old-week row, then the first rows trimmed' 7200 12
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
-300 z 99 $OLD
1005 a 99
1200 a 12
1201 a 6
1300 b 7
1500 c 8
ROWS
stays 'falling values in one session' 1600 99
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
-300 z 99 $OLD
1005 a 99
1044 a 1
1043 a 99
1051 b 2
1052 c 3
ROWS
stays 'rows out of time order' 1100 99
# the same two histories inside the first 10 minutes: their high values do not count, on every call alike
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
-300 z 99 $OLD
5 a 99
200 a 12
201 a 6
300 b 7
500 c 8
700 c 8
ROWS
stays 'falling values within 10 minutes' 800 8
rows > "$MEGAVIBE_USAGE_FILE" <<ROWS
-300 z 99 $OLD
5 a 99
44 a 1
43 a 99
51 b 2
52 c 3
ROWS
stays 'rows out of time order within 10 minutes' 100 3

# ---- a Codex window that restarts early: the reset time follows the newest reading, the old one is never shown again
MEGAVIBE_ROUTER_PROVIDER=codex; export MEGAVIBE_ROUTER_PROVIDER
CR=$((W + 300000)); CN=$((W + 1000 + 604800))
{ codex "$((W - 90000))" 80 "$CR"; codex "$((W + 900))" 99 "$CR"; } > "$T/codex/sessions/x/rollout-1.jsonl"
fresh; at 950 codex > /dev/null
check 'codex before the restart: the old window' '[ "$(used 950)" = 99 ]'
codex "$((W + 1000))" 0 "$CN" > "$T/codex/sessions/x/rollout-2.jsonl"
for s in 1000 1060 80000; do
  o=$(at "$s" forecast)
  check "codex $((s - 1000)) s after the restart: used 0, the new reset date" '[ "$(cut -d"|" -f2 <<<"$o")" = 0 ] && awk -v d="$(cut -d"|" -f10 <<<"$o")" -v w="$((CN - W - s))" "BEGIN{x = d * 86400 - w; exit !(x < 1 && x > -1)}"'
done
check 'codex after the restart: the band line names the new window' '[[ "$(at 1060 codex)" == *"0% used, resets in 6d" ]]'

printf 'passed=%s failed=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
