#!/bin/bash
# /bin/bash tests/usage-forecast.test.sh — fixtures only: scratch HOME, stub codex and launchctl.
# Covers `usage-route.sh forecast` (steady, burst, quiet, sparse, rollover, drop, early, stale, Codex) and the
# opt-in default of scripts/usage-probe.sh.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/usage-forecast.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
NOW=2000000040
mkdir -p "$T/home" "$T/mv/usage" "$T/codex/sessions/x" "$T/bin"
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW=$NOW
export MEGAVIBE_USAGE_FILE="$T/mv/usage/claude.jsonl" MEGAVIBE_USAGE_STATE="$T/mv/usage/state.json"
export MEGAVIBE_CODEX_HOME="$T/codex" MEGAVIBE_CODEX_STATE="$T/mv/usage/codex-state.json"
export MEGAVIBE_USER_SETTINGS="$T/settings.json" MEGAVIBE_ROUTER_PROVIDER=claude
unset MEGAVIBE_USAGE_TARGET
row() { printf '{"t":%s,"sid":"fixture-session","sd":{"p":%s,"r":%s}}\n' "$((NOW - $1 * 3600))" "$2" "$3"; }   # HOURS_AGO USED RESET
fc() { /bin/bash "$REPO/scripts/usage-route.sh" forecast; }
f() { printf '%s\n' "$o" | cut -d'|' -f"$1"; }   # 2 used, 3 pace, 4 forecast, 5 spare, 6 spend, 7 basis; 9-15 budget and quality
near() { awk -v a="$1" -v b="$2" -v e="${3:-0.2}" 'BEGIN {exit !(a != "" && a-b <= e && b-a <= e)}'; }
R=$((NOW + 300000))   # 50 percent of the week elapsed, 83.33 h left

# ramp FROM_H_AGO TO_H_AGO P_START P_END RESET [LAG]: a reading every 10 minutes, linear in used percent (fractional: only the
# arithmetic is under test); LAG subtracts that many points from every other reading (a session whose figure lags)
ramp() { awk -v n="$NOW" -v a="$1" -v b="$2" -v p0="$3" -v p1="$4" -v r="$5" -v lag="${6:-0}" 'BEGIN {
  k = int((a - b) * 6); for (i = 0; i <= k; i++) { h = a - (a - b) * i / k; p = p0 + (p1 - p0) * i / k - ((i % 2) ? lag : 0);
  printf "{\"t\":%d,\"sid\":\"fixture-session\",\"sd\":{\"p\":%.3f,\"r\":%d}}\n", n - h * 3600, p, r } }'; }

# Synthetic scheduled start: a busy prior window, then little use and a short burst.
EARLY=$((NOW + 604800 - 18 * 3600))
{ row 24 60 $((EARLY - 604800)); row 18 80 $((EARLY - 604800)); row 18 0 $EARLY; row 1 0 $EARLY; row 0 4 $EARLY; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'first day: small actual use stays below the cap despite a steep recent pace' 'near "$(f 4)" 37.3 && [ "$(f 12)" = unreliable-early-window ]'
check 'first day: actual budget is independent of the forecast' 'near "$(f 9)" 91 && near "$(f 10)" 6.25 && near "$(f 11)" 14.56 && [ "$(f 13)" = fresh ]'
for elapsed in 86399 86400; do
  row 0 4 $((NOW + 604800 - elapsed)) > "$MEGAVIBE_USAGE_FILE"
  o=$(fc); quality=estimate; [ "$elapsed" = 86400 ] || quality=unreliable-early-window
  check "scheduled start boundary $elapsed" '[ "$(f 12)" = "$quality" ]'
done
# A redemption inside an older window does not create a scheduled first day.
printf '{"t":%s,"st":{"fixture-session":40}}\n' "$((NOW - 1800))" > "$T/mv/usage/claude-redeemed.jsonl"
printf '{"t":%s,"sid":"fixture-session","sd":{"p":4,"r":%s}}\n' "$NOW" "$R" > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'recent redemption: accepted actual budget without the scheduled-start warning' '[ "$(f 2)" = 4 ] && [ "$(f 12)" = estimate ] && near "$(f 9)" 91'
printf '{"t":%s,"sid":"fixture-session","sd":{"p":4,"r":%s}}\n' "$NOW" "$EARLY" > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'redemption within the scheduled first day: no early warning on restarted usage' '[ "$(f 12)" = estimate ]'
rm -f "$T/mv/usage/claude-redeemed.jsonl"
# An overlapping earlier window is evidence of an unscheduled restart.
{ row 20 60 $((NOW + 2 * 86400)); row 0 4 $EARLY; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'unscheduled restart: no first-day warning' '[ "$(f 12)" = estimate ]'

# A steady midpoint has the same forecast as its recent pace.
MID=$((NOW + 84 * 3600))
ramp 30 0 27 42 $MID > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'mid-window steady pace: unchanged half-point hourly rate and forecast' 'near "$(f 3)" 0.5 0.001 && near "$(f 4)" 84 && [ "$(f 12)" = estimate ]'
check 'ordinary fields preserve spare and spend meanings' 'near "$(f 5)" 11 && near "$(f 6)" 0.63 0.01 && [ "$(f 7)" = elapsed-window ] && [ -n "$(f 8)" ]'
# Recent bursts and idle gaps do not change the elapsed-window denominator.
{ row 30 42 $MID; row 1 42 $MID; row 0 42 $MID; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'same used and elapsed window: same ordinary forecast despite a quiet recent history' 'near "$(f 4)" 84'
{ row 30 0 $MID; row 1 0 $MID; row 0 42 $MID; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'same used and elapsed window: same ordinary forecast despite a recent burst' 'near "$(f 4)" 84'
{ row 1 42 $MID; row 0 41 $MID; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'lagging session cannot lower the selected actual reading or budget' '[ "$(f 2)" = 42 ] && near "$(f 9)" 53 && near "$(f 4)" 84'
row 0 42 $MID > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'single reading: elapsed-window forecast and actual budget exist' 'near "$(f 4)" 84 && near "$(f 11)" 15.142857 0.00001'
# A tolerated future observation can supply actual usage but no elapsed pace history.
printf '{"t":%s,"sid":"fixture-session","sd":{"p":4,"r":%s}}\n' "$((NOW + 60))" "$MID" > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'fresh actual data without pace history: budget stays available' '[ -z "$(f 4)" ] && [ "$(f 12)" = unavailable ] && [ "$(f 13)" = fresh ] && near "$(f 9)" 91'
row 0 4 $((NOW - 1)) > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'expired window: neither budget nor forecast is available' '[ -z "$(f 4)$(f 9)$(f 11)" ] && [ "$(f 13)" = unavailable ]'
# Speed remains bounded at the history cap.
awk -v n="$NOW" -v r="$R" 'BEGIN { for (i = 5000; i >= 0; i--) printf "{\"t\":%d,\"sid\":\"fixture-session\",\"sd\":{\"p\":40,\"r\":%d}}\n", n - i * 10, r }' > "$MEGAVIBE_USAGE_FILE"
start=$SECONDS; o=$(fc)
check '5000 readings: the forecast returns in under 2 s' '[ $((SECONDS - start)) -lt 2 ] && [ -n "$(f 4)" ]'

# Codex cache: a warm cache of a window that has since reset must not hide the new window (real clock: the cache is off under
# a pinned MEGAVIBE_NOW)
RT=$(mktemp -d "$T/rt.XXXXXX"); mkdir -p "$RT/sessions/y"; N0=$(date +%s)
ts0() { jq -nr --argjson t "$1" '$t | todateiso8601'; }
cx() { printf '{"timestamp":"%s","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s}}}}\n' "$(ts0 "$1")" "$2" "$3"; }
{ cx "$((N0 - 7200))" 40 "$((N0 + 2))"; cx "$((N0 - 60))" 50 "$((N0 + 2))"; } > "$RT/sessions/y/rollout-1.jsonl"
env -u MEGAVIBE_NOW MEGAVIBE_CODEX_HOME="$RT" MEGAVIBE_ROUTER_PROVIDER=codex /bin/bash "$REPO/scripts/usage-route.sh" forecast > /dev/null
sleep 3
cx "$(date +%s)" 1 "$((N0 + 604800))" >> "$RT/sessions/y/rollout-1.jsonl"
o=$(env -u MEGAVIBE_NOW MEGAVIBE_CODEX_HOME="$RT" MEGAVIBE_ROUTER_PROVIDER=codex /bin/bash "$REPO/scripts/usage-route.sh" forecast)
check 'codex warm cache across a reset: the new window is seen at once, not blank' '[ -n "$(f 4)" ]'

# stale reading (older than 6 h inside a live window): unknown, never spare capacity
{ row 9 50 $R; row 8 51 $R; } > "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'stale reading: empty forecast' '[ -z "$(f 4)" ]'

# no data / missing file
rm -f "$MEGAVIBE_USAGE_FILE"
o=$(fc)
check 'no history: provider and empty fields, exit 0' '[ "$o" = "claude|||||||||||unavailable|unavailable||missing" ]'

# target override
ramp 30 0 25 55 $R > "$MEGAVIBE_USAGE_FILE"
o=$(MEGAVIBE_USAGE_TARGET=100 fc)
check 'target 100: spare is 100 minus the forecast' 'near "$(f 5)" "$(awk -v x="$(f 4)" "BEGIN{print 100-x}")" 0.2'

# Every forecast has fifteen fields; a junk target falls back to 95.
{ row 30 40 $R; row 0 55 $R; } > "$MEGAVIBE_USAGE_FILE"
o=$(MEGAVIBE_USAGE_TARGET=abc fc)
check 'forecast with evidence: fifteen fields; junk target uses 95' '[ "$(printf "%s" "$o" | tr -cd "|" | wc -c | tr -d " ")" = 14 ] && near "$(f 5)" "$(awk -v x="$(f 4)" "BEGIN{print 95-x}")" 0.2'
# No history still carries fifteen fields.
rm -f "$MEGAVIBE_USAGE_FILE"; o=$(fc)
check 'no history: fifteen fields' '[ "$(printf "%s" "$o" | tr -cd "|" | wc -c | tr -d " ")" = 14 ]'

# status and pace lines are unchanged by the forecast mode (field counts)
o=$(/bin/bash "$REPO/scripts/usage-route.sh" pace)
check 'pace keeps its seven fields' '[ "$(printf "%s" "$o" | tr -cd "|" | wc -c | tr -d " ")" = 6 ]'
o=$(/bin/bash "$REPO/scripts/usage-route.sh" status --peek)
check 'status keeps its six fields' '[ "$(printf "%s" "$o" | tr -cd "|" | wc -c | tr -d " ")" = 5 ]'
check 'forecast mode never writes routing state' '[ ! -e "$MEGAVIBE_USAGE_STATE" ]'

# Exercise the real balance branch with fixed actual budgets and independent forecast signals.
{
  cat <<'STUB'
if [ "${1:-}" = forecast ]; then
  if [ "${MEGAVIBE_ROUTER_PROVIDER:-claude}" = codex ]; then printf '%s\n' "$BALANCE_FIXTURE_CODEX"
  else printf '%s\n' "$BALANCE_FIXTURE_CLAUDE"; fi
  exit 0
fi
STUB
  cat "$REPO/scripts/usage-route.sh"
} > "$T/balance-route.sh"
export BALANCE_FIXTURE_CLAUDE='claude|80|0|80|15|0|elapsed-window|80|15|2|7.5|estimate|fresh||missing'
for signal in 12 160 500 ''; do
  export BALANCE_FIXTURE_CODEX="codex|4|0|$signal|0|0|elapsed-window||91|6.25|14.56|unreliable-early-window|fresh||missing"
  o=$(bash "$T/balance-route.sh" balance)
  check "forecast signal '$signal' cannot veto the larger actual daily budget" '[[ "$o" == codex\|* ]]'
done
for state in 'fresh|85|fresh' 'fresh|20|stale' 'unavailable||missing'; do
  export BALANCE_FIXTURE_CODEX="codex|4|0|0|0|0|elapsed-window||91|6.25|14.56|estimate|$state"
  o=$(bash "$T/balance-route.sh" balance)
  check "actual pressure or freshness $state prevents a Codex preference" '[[ "$o" == claude\|* ]]'
done
export BALANCE_FIXTURE_CODEX='codex|100|0|0|0|0|elapsed-window||0|2|0|estimate|fresh||missing'
o=$(bash "$T/balance-route.sh" balance)
check 'actual cap prevents allocation despite a low forecast' '[[ "$o" == claude\|* ]]'
export BALANCE_FIXTURE_CLAUDE='claude|50|0|0|0|0|elapsed-window||45|4|11.251|estimate|fresh||missing'
export BALANCE_FIXTURE_CODEX='codex|50|0|0|0|0|elapsed-window||45|4|11.252|estimate|fresh||missing'
o=$(bash "$T/balance-route.sh" balance)
check 'preference compares unrounded daily budgets' '[[ "$o" == codex\|* ]]'

# Codex uses elapsed-window pace even with sparse history; no record means unknown.
ts() { jq -nr --argjson t "$1" '$t | todateiso8601'; }
codex() { printf '{"timestamp":"%s","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s}}}}\n' "$(ts "$1")" "$2" "$3"; }
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex without records: unknown' '[ "$(f 1)" = codex ] && [ -z "$(f 4)" ]'
{ codex "$((NOW - 3600))" 20 "$R"; codex "$NOW" 21 "$R"; } > "$T/codex/sessions/x/rollout-1.jsonl"
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex, two readings: elapsed-window pace' '[ "$(f 7)" = elapsed-window ] && near "$(f 3)" 0.248 0.001'
{ codex "$((NOW - 30 * 3600))" 10 "$R"; codex "$((NOW - 6 * 3600))" 16 "$R"; codex "$NOW" 20 "$R"; } > "$T/codex/sessions/x/rollout-1.jsonl"
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex, extended history: elapsed-window forecast' '[ "$(f 7)" = elapsed-window ] && near "$(f 4)" 39.7'

{ codex "$((NOW - 29 * 3600))" 20 "$R"; codex "$((NOW - 23 * 3600))" 32 "$R"; } > "$T/codex/sessions/x/rollout-1.jsonl"
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex reading inside its freshness limit: elapsed-window estimate' '[ "$(f 7)" = elapsed-window ] && near "$(f 4)" 63.5'

# probe-style history: one rollout file per half-hour reading over 24 h must all count (the forecast reads up to 3000 files, not 6)
mkdir -p "$T/codex/sessions/p"; : > "$T/codex/sessions/x/rollout-1.jsonl"
for i in $(seq 0 47); do m=$((i * 30)); u=44; [ "$m" -gt 360 ] && u=$((20 + (1440 - m) / 50)); codex "$((NOW - m * 60))" "$u" "$R" > "$T/codex/sessions/p/rollout-$(printf %02d $i).jsonl"; done
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'probe-style history: selected use supplies the elapsed-window forecast' 'awk -v x="$(f 4)" "BEGIN{exit !(x > 60)}"'
rm -r "$T/codex/sessions/p"

# one busy rollout: 1.3 MB of tool output between the anchors and the recent readings must not hide the 24 h baseline
mkdir -p "$T/codex/sessions/b"; : > "$T/codex/sessions/x/rollout-1.jsonl"
{ codex "$((NOW - 24 * 3600))" 20 "$R"; codex "$((NOW - 6 * 3600))" 20 "$R"
  head -c 1300000 /dev/zero | tr '\0' 'x' | fold -w 4000 | sed 's/^/{"type":"tool","out":"/; s/$/"}/'
  for m in 50 40 30 20 10 0; do codex "$((NOW - m * 60))" "$((20 + (50 - m) / 5))" "$R"; done; } > "$T/codex/sessions/b/rollout-big.jsonl"
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'busy rollout over 1 MB: the forecast retains the selected window' '[ "$(f 7)" = elapsed-window ]'
rm -r "$T/codex/sessions/b"

# Balance leads with actual budget and labels the secondary forecast.
ramp 30 0 25 55 $R > "$MEGAVIBE_USAGE_FILE"
{ codex "$((NOW - 30 * 3600))" 20 "$R"; codex "$((NOW - 6 * 3600))" 20 "$R"; codex "$NOW" 20 "$R"; } > "$T/codex/sessions/x/rollout-1.jsonl"
o=$(MEGAVIBE_ROUTER_PROVIDER=claude /bin/bash "$REPO/scripts/usage-route.sh" balance --peek)
check 'balance: prefers codex and leads with actual daily budgets' '[[ "$o" == codex\|*"points/day before reserve"*"forecast ~"*"advisory only"* ]]'

# Sparse rollout streams retain the selected usage and elapsed-window denominator.
mkdir -p "$T/codex/sessions/many"; : > "$T/codex/sessions/x/rollout-1.jsonl"
for i in $(seq 0 139); do m=$((i * 3)); u=20; [ "$m" -lt 180 ] && u=$(awk -v m="$m" 'BEGIN { printf "%.2f", 20 + (180 - m) / 30 }'); codex "$((NOW - m * 60))" "$u" "$R" > "$T/codex/sessions/many/rollout-$(printf %03d $i).jsonl"; done
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex, sparse rollouts: ordinary pace uses elapsed window time' 'awk -v x="$(f 3)" "BEGIN{exit !(x > 0.3 && x < 0.32)}"'
rm -r "$T/codex/sessions/many"

# Dense rollout streams still produce an elapsed-window forecast within the read budget.
mkdir -p "$T/codex/sessions/flood"; : > "$T/codex/sessions/x/rollout-1.jsonl"
for i in $(seq 0 480); do m=$((i * 3)); u=40; [ "$m" -gt 1200 ] && u=$(awk -v m="$m" 'BEGIN { printf "%.2f", 40 * (1440 - m) / 240 }'); [ "$m" -gt 1440 ] && u=0; codex "$((NOW - m * 60))" "$u" "$R" > "$T/codex/sessions/flood/rollout-$(printf %04d $i).jsonl"; done
start=$SECONDS; o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'codex, dense rollouts: elapsed-window forecast and bounded read' '[ $((SECONDS - start)) -lt 6 ] && awk -v x="$(f 4)" "BEGIN{exit !(x > 79 && x < 80)}"'
rm -r "$T/codex/sessions/flood"

# Seven concurrent Codex streams, one rollout each every 3 minutes for 8 days (26880 files): the sampled forecast must match the same
# readings consolidated in one rollout within 2 points, inside the read budget.
FL="$T/codex/sessions/flood8"; mkdir -p "$FL"; : > "$T/codex/sessions/x/rollout-1.jsonl"
PREVR=$((R - 604800)); BASE=$(date +%s)
GEN='
  my ($dir, $now, $base, $r, $pr, $mode) = @ARGV; my $i = 0; my $one;
  if ($mode eq "one") { open($one, ">", "$dir/rollout-all.jsonl") or die }
  for my $m (reverse(0 .. 11520)) {
    next if $m % 3;
    my ($u, $rr) = $m < 4900 ? (20 + (4900 - $m) * 30 / 4900, $r) : (80 - ($m - 4900) * 40 / 6620, $pr);
    $u = 0 if $u < 0;
    for my $st (0 .. 6) {
      my $t = $now - $m * 60 - $st; my @g = gmtime($t);
      my $line = sprintf(q({"timestamp":"%04d-%02d-%02dT%02d:%02d:%02dZ","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%.2f,"window_minutes":10080,"resets_at":%d}}}}) . "\n", $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0], $u, $rr);
      if ($mode eq "one") { print $one $line }
      else { my $f = sprintf("%s/rollout-%06d.jsonl", $dir, $i++); open(my $h, ">", $f) or die; print $h $line; close $h; my $mt = $base - $m * 60 - $st; utime($mt, $mt, $f) }
    }
  }'
perl -e "$GEN" "$FL" "$NOW" "$BASE" "$R" "$PREVR" many
start=$SECONDS; o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc); mt=$((SECONDS - start)); fm=$(f 4)
check 'codex, 26880 rollouts over 8 days: the sampled forecast is a number and the read takes under 6 s' '[ -n "$fm" ] && [ "$mt" -lt 6 ]'
rm -r "$FL"; mkdir -p "$FL"
perl -e "$GEN" "$FL" "$NOW" "$BASE" "$R" "$PREVR" one
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc); fc1=$(f 4)
check 'codex, 26880 rollouts: the sampled forecast is within 2 points of the consolidated forecast' 'near "$fm" "$fc1" 2'
rm -r "$FL"

# a 1.5 GB-equivalent set of rollout tails (450 files of 3.4 MB, sparse) finishes inside the budget with a number, not unknown
BG="$T/codex/sessions/big"; mkdir -p "$BG"
perl -e '
  my ($dir, $now, $base, $r) = @ARGV;
  for my $i (0 .. 449) { my $m = $i * 25; my $f = sprintf("%s/rollout-%04d.jsonl", $dir, $i); open(my $h, ">", $f) or die; truncate($h, 3_400_000); seek($h, 3_399_000, 0);
    my @g = gmtime($now - $m * 60); my $u = 20 + (11250 - $m) * 20 / 11250; $u = 20 if $m > 4900;
    printf $h "\n" . q({"timestamp":"%04d-%02d-%02dT%02d:%02d:%02dZ","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%.2f,"window_minutes":10080,"resets_at":%d}}}}) . "\n", $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0], $u, $r;
    close $h; my $mt = $base - $m * 60; utime($mt, $mt, $f) }' "$BG" "$NOW" "$BASE" "$R"
start=$SECONDS; o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc); mt=$((SECONDS - start))
check 'codex, 450 files of 3.4 MB (1.5 GB of tails): a forecast, not unknown, inside 4 s' '[ -n "$(f 4)" ] && [ "$mt" -lt 4 ]'
rm -r "$BG"

# 222 rollouts over 8 days (every 10 minutes for 6 hours, then hourly), each a usage record followed by 6 MB of tool output (about 1.1 GB of tails: more than the default
# 128 MB budget can widen into): the budget must run out evenly, and the 24 h baseline survives (reader finding: 40 printed, 120 expected)
GENP='
  my ($dir, $now, $base, $r, $pad) = @ARGV;
  for my $h (0 .. 221) { my $m = $h < 36 ? $h * 10 : ($h - 30) * 60; my $u = $m < 1200 ? 40 : $m > 1440 ? 0 : 40 * (1440 - $m) / 240;
    my @g = gmtime($now - $m * 60); my $f = sprintf("%s/rollout-%04d.jsonl", $dir, $h); open(my $o, ">", $f) or die;
    printf $o q({"timestamp":"%04d-%02d-%02dT%02d:%02d:%02dZ","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":%.2f,"window_minutes":10080,"resets_at":%d}}}}) . "\n", $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0], $u, $r;
    if ($pad) { truncate($o, 6_000_000) } close $o; my $mt = $base - $m * 60; utime($mt, $mt, $f) }'
PD="$T/codex/sessions/padded"; mkdir -p "$PD"; : > "$T/codex/sessions/x/rollout-1.jsonl"
perl -e "$GENP" "$PD" "$NOW" "$BASE" "$R" 0
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc); fsmall=$(f 4)
rm -r "$PD"; mkdir -p "$PD"
perl -e "$GENP" "$PD" "$NOW" "$BASE" "$R" 1
o=$(MEGAVIBE_ROUTER_PROVIDER=codex fc); fpad=$(f 4)
check 'codex, 222 rollouts padded to 6 MB (far more than the budget widens into): within 2 points of the same readings unpadded' 'near "$fpad" "$fsmall" 2'
rm -r "$PD"

# the sampler reads at least 50 files whatever the clock says, and widens a slice that holds no record
mkdir -p "$T/codex/sessions/clk"; : > "$T/codex/sessions/x/rollout-1.jsonl"
for i in $(seq 0 59); do m=$((i * 3)); u=$(awk -v m="$m" 'BEGIN { printf "%.2f", 30 + (180 - m) / 12 }'); codex "$((NOW - m * 60))" "$u" "$R" > "$T/codex/sessions/clk/rollout-$(printf %03d $i).jsonl"; done
o=$(MEGAVIBE_ROLLOUT_SECONDS=0 MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'sampler with a zero time budget: still a forecast (the first 50 files are always read)' '[ -n "$(f 4)" ]'
rm -r "$T/codex/sessions/clk"
mkdir -p "$T/codex/sessions/pad"
for i in $(seq 0 19); do m=$((i * 60)); f="$T/codex/sessions/pad/rollout-$(printf %03d $i).jsonl"; codex "$((NOW - m * 60))" "$((20 + (1200 - m) / 40))" "$R" > "$f"; head -c 400000 /dev/zero | tr '\0' 'x' | fold -w 4000 >> "$f"; done
o=$(MEGAVIBE_ROLLOUT_BUDGET=200000 MEGAVIBE_ROUTER_PROVIDER=codex fc)
check 'sampler with a tiny per-file allowance and 400 KB of tool output after each record: the slice is widened, a forecast is printed' '[ -n "$(f 4)" ]'
rm -r "$T/codex/sessions/pad"

# an EMPTY warm cache hides the first valid reading for seconds, not two minutes
RE=$(mktemp -d "$T/re.XXXXXX"); mkdir -p "$RE/sessions/z"; N1=$(date +%s)
: > "$RE/sessions/z/rollout-1.jsonl"
env -u MEGAVIBE_NOW MEGAVIBE_CODEX_HOME="$RE" MEGAVIBE_ROUTER_PROVIDER=codex /bin/bash "$REPO/scripts/usage-route.sh" forecast > /dev/null
cx "$N1" 2 "$((N1 + 400000))" >> "$RE/sessions/z/rollout-1.jsonl"
sleep 16
o=$(env -u MEGAVIBE_NOW MEGAVIBE_CODEX_HOME="$RE" MEGAVIBE_ROUTER_PROVIDER=codex /bin/bash "$REPO/scripts/usage-route.sh" forecast)
check 'codex, empty warm cache then a first reading: seen after 15 s, not hidden for 2 minutes' '[ -n "$(f 4)" ]'

# ---- the probe: run by the PA's node only, throttled, never scheduled by itself -----------------------------------
cat > "$T/bin/codex" <<'STUB'
#!/bin/bash
[ "${1:-}" = exec ] && [ "${2:-}" = "--help" ] && exit 0
printf '%s\n' "$*" >> "$STUB_LOG"
exit 0
STUB
# The probe runs codex under the worker allow-list (worker-env.sh), which does not carry STUB_*: paths are written in.
sed -i.bak "s|\$STUB_LOG|$T/codex.log|g" "$T/bin/codex"
chmod +x "$T/bin/codex"
export STUB_LOG="$T/codex.log" PATH="$T/bin:$PATH" MEGAVIBE_CODEX_BIN="$T/bin/codex"
P="$REPO/scripts/usage-probe.sh"
o=$(/bin/bash "$P" status 2>&1)
check 'probe: status says off without pa.on, no Codex call' '[[ "$o" == *"probe: off"* ]] && [ ! -e "$STUB_LOG" ]'
mkdir -p "$T/mv/node"; : > "$T/mv/node/pa.on"
o=$(/bin/bash "$P" status 2>&1)
check 'probe: status says on with pa.on' '[[ "$o" == *"probe: on"* ]]'
mv "$T/mv/node/pa.on" "$T/mv/node/pa.was"
check 'no installer: install is refused and the code has no scheduler calls' '! /bin/bash "$P" install >/dev/null 2>&1 && ! grep -vE "^[[:space:]]*#" "$P" | grep -qE "launchctl|LaunchAgent|plist"'
check 'only the node, the wrapper and the setup lists name the probe' \
  '! grep -rln "usage-probe" "$REPO/init.sh" "$REPO/template" "$REPO/scripts" 2>/dev/null | grep -vE "scripts/usage-probe.sh|template/node/node.sh" | grep -q .'
export MEGAVIBE_CODEX_HOME="$T/codex-none"; mkdir -p "$T/codex-none/sessions"
/bin/bash "$P" run --every 30 >/dev/null 2>&1
check 'run with no recent reading: one cheap read-only Codex call, logged, stamped' '[ "$(wc -l < "$STUB_LOG" | tr -d " ")" = 1 ] && grep -q -- "-s read-only" "$STUB_LOG" && grep -q -- "gpt-6-luna" "$STUB_LOG" && grep -q "rc=0" "$T/mv/usage/probe.log" && [ -e "$T/mv/usage/probe.stamp" ]'
mv "$STUB_LOG" "$STUB_LOG.1"
o=$(/bin/bash "$P" run --every 30 2>&1)
check 'run --every 30 right after a probe: throttled, no call' '[[ "$o" == *"under 30 min"* ]] && [ ! -e "$STUB_LOG" ]'
touch -t 197001020000 "$T/mv/usage/probe.stamp"
/bin/bash "$P" run --every 30 >/dev/null 2>&1
check 'run --every 30 with an old stamp: probes again' '[ "$(wc -l < "$STUB_LOG" | tr -d " ")" = 1 ]'
mkdir -p "$T/codex-none/sessions/fixture-session"; : > "$T/codex-none/sessions/fixture-session/rollout-1.jsonl"
mv "$STUB_LOG" "$STUB_LOG.2"; touch -t 197001020000 "$T/mv/usage/probe.stamp"
o=$(/bin/bash "$P" run --every 30 2>&1)
check 'run with a Codex reading under 15 min old: skipped, no call' '[[ "$o" == *"under 15 min"* ]] && [ ! -e "$STUB_LOG" ]'
# a Codex whose worker outlives it: the deadline ends the whole process group
cat > "$T/bin/codex-slow" <<'STUB'
#!/bin/bash
[ "${1:-}" = exec ] && [ "${2:-}" = "--help" ] && exit 0
( sleep 5; : > "$STUB_MARK" ) &
wait
STUB
sed -i.bak "s|\$STUB_MARK|$T/worker-marker|g" "$T/bin/codex-slow"
chmod +x "$T/bin/codex-slow"
export STUB_MARK="$T/worker-marker"; rm -f "$STUB_MARK"
touch -t 197001020000 "$T/mv/usage/probe.stamp"; rm -r "$T/codex-none/sessions/fixture-session"
sed -E 's/bounded (--env )?120/bounded \11/' "$P" > "$T/probe-fast.sh"; cp "$REPO/scripts/worker-env.sh" "$T/"
MEGAVIBE_CODEX_BIN="$T/bin/codex-slow" /bin/bash "$T/probe-fast.sh" run >/dev/null 2>&1
sleep 6
check 'probe deadline: the worker the Codex left behind is ended too (no marker), rc 142 logged' '[ ! -e "$STUB_MARK" ] && grep -q "rc=142" "$T/mv/usage/probe.log"'
o=$(/bin/bash "$P" run --every abc 2>&1); rc=$?
check 'run --every with a bad value: usage error' '[ "$rc" = 2 ]'

printf 'passed=%s failed=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
