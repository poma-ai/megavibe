#!/usr/bin/env bash
# usage-route.sh — subscription-first routing from the Claude usage history.
#
#   usage-route.sh claude     one line: band|model|effort|reason (| not tab: read collapses empty tab fields)
#   usage-route.sh advisory   one sentence for a session, or nothing in the normal band
#   usage-route.sh band       just the band name (over | normal | under)
#   usage-route.sh codex      the same line for Codex: band||effort|reason (effort is always empty: reviews use the config's own)
#   usage-route.sh codex-band just the Codex band name
#   usage-route.sh pick       one line: `claude|codex <reason>` — which subscription the next unit of work goes to (rule at
#                             pick_line below); `- <reason>` only when neither side has a fresh weekly reading
#   usage-route.sh balance    one line: prefer|sentence — the pick worded for optional work (digests, exploration,
#                             second opinions); prefer is - only when neither side is readable. When the picked side
#                             has no room either, the sentence says to defer optional work
#   usage-route.sh status     band|used|proj|rem|stale|reason for the weekly window of $MEGAVIBE_ROUTER_PROVIDER (claude, default, or codex)
#   usage-route.sh pace       provider|used|elapsed_pct|linear_proj|recent_pts_per_day|recent_proj|remaining_days
#                             display only; linear from 5% elapsed, recent from samples within the last 6h that span at least 2h
#   usage-route.sh forecast   provider|used|fc_pace_per_h|forecast|spare|spend_per_h|basis|forecast_7d|points_left|days_left|points_per_day|quality|freshness|five_hour_used|five_hour_freshness (read-only)
#     --peek --credit-display adds a labelled credit-deadline forecast when available.
#   usage-route.sh status-pace internal: status fields followed by pace fields from one history snapshot
#   usage-route.sh windows    which Claude windows Claude Code reports (five_hour / seven_day), from the statusline's key-name record
#   usage-route.sh sprint     provider|state|hours_left|used|forecast|spare|spend_per_h|basis|reason|five_hour_projected (end-of-window sprint, see below; read-only)
#   usage-route.sh sprint-advice  one sentence per subscription in the sprint state (Claude, then Codex), else nothing
#   usage-route.sh redeemed [epoch]  record a redeemed reset credit (MEGAVIBE_ROUTER_PROVIDER picks claude or codex); see README
#   usage-route.sh sprint-render  the same sentences from sprint rows read on stdin (no second read of the history)
#
# Forecast (added 2026-11-22, reworked 2026-11-24; the ordinary forecast reworked again to elapsed days; extra trailing fields,
# nothing existing changed). Ordinary forecast: consumption divided by elapsed days of the selected window (one-hour denominator floor),
# projected through the time left. Redemption marks retain their segmentation and accepted post-credit readings.
# The first eight fields retain their meanings: pace/hour, forecast = used + pace * hours_left,
# spare = target - forecast (target 95, MEGAVIBE_USAGE_TARGET), spend/hour = actual points left / hours_left,
# basis = elapsed-window, and forecast_7d = the trailing seven-day estimate.
# Appended budget: max(0, target - actual_used), days until reset, and points/day, unrounded and before reserve.
# Budget needs fresh actual data, independently of pace history. Quality: unreliable-early-window during the first
# 24 elapsed hours of a scheduled window, estimate later, unavailable on invalid forecast inputs. Marks and observed
# overlapping earlier windows indicate restarts; absent that evidence, the scheduled start is reset minus seven days.
# Freshness: fresh or unavailable for the weekly budget; fresh, stale or missing for the five-hour reading.
# These are shared account budgets. Balance, tick and the hook lead with actual usage and the daily budget.
# Sprint keeps the recent-pace blend: 0.6 * trailing 6h + 0.4 * trailing 24h, else 6h, 24h, 7d or window average.
# Trailing use sums window peaks minus baselines across resets, never row-to-row changes from lagging sessions.
# Reset stamps within three minutes are grouped; overlapping windows are excluded from trailing sums.
# SHORTCUT: the history is the last 5000 rows (about 7 days at one row per two minutes; denser logs keep less). The Codex
# history is a time-bucketed sample of the last 8 days of rollout files under a byte and time budget (see _rollout_sample),
# so a heavy account loses resolution, not the baselines; the 2-minute Codex cache (15 s when empty) can hold a figure from before
# the newest reading. The forecast is clipped at 999.
# The bands still decide on the straight-line projection (hysteresis and the `under` guard were tuned on it); pick and
# balance use actual daily budgets. Status and pace retain their field contracts.
#
#
# End-of-window sprint (added 2026-11-23; advice only, no band, launch or balance decision reads it): quota left at a
# reset is lost, and in the last hours the forecast is short-range enough to spend down to a tighter margin than
# the week-long 95 target allows. state is `sprint` when ALL hold, else `-` with the reason in the ninth field:
#   outside      the weekly window has more than MEGAVIBE_SPRINT_HOURS (4) hours left, under 10 minutes left
#                (nothing useful can start, and the per-hour figure would be absurd), or no live window
#   no-forecast  no recent-pace forecast, or the newest reading is over 35 minutes old (Codex writes one only
#                when called; an old reading under-states use and is no basis for spending the last points)
#   5h-hot       the five-hour window is at 85 or more, counting its climb (the highest rate over every pair of a recent and an earlier reading) continued for a
#                30-minute unit and through the age of the higher reading of the pair: top-tier work would only hit that limit
#   no-room      less than two points between the forecast, or the used percent, and the sprint target
#                (MEGAVIBE_SPRINT_TARGET, 99; a whole number below 100, so the 100 backstop is never the aim):
#                a whole-percent reading can be almost a point low and other sessions spend from the same
#                account; or the ordinary target is not below the sprint target
#   off          MEGAVIBE_SPRINT=0
# The sprint's pace is conservative: it also includes the steepest rise of 2 points or more over every pair of a recent
# reading (the last 90 minutes) and an earlier one (within 90 minutes of it, or the row just before it whatever its age),
# rated (rise + 1) over the time from the earlier reading to now, floored at 30 minutes (whole-percent readings; a single
# one-point tick is noise; an earlier dip does not switch it off; basis suffix `+burst`), and the forecast is projected
# from the newest reading to the reset, not from now.
# Known gap: a Codex history whose uncached scan takes over 2 s (the advice's per-provider alarm) reports `unknown`
# for Codex, and the hook then keeps the state it last told (fails closed: no new advice, no false advice).
# With no usage data at all the line is `provider|-||||||||` (ten fields, empty); a provider without a five-hour
# reading is not held back by the 5h-hot rule.
# spare = sprint target - forecast; spend = points per hour from now, for the whole account, that would reach the
# sprint target. Both are estimates. Inside the window the Codex reading is re-read past the two-minute cache, so
# a reading written since (100 included) ends the state at the next call.
#
# Input: ~/.megavibe/usage/claude.jsonl, appended by template/statusline.sh from the
# statusline's account-wide rate_limits (five_hour / seven_day used_percentage and
# resets_at). Claude Code has no usage API, so the history is the only source.
# Codex: the newest rate_limits records Codex wrote into ~/.codex/sessions/**/rollout-*.jsonl
# (weekly window, ChatGPT-login only). Only THIS machine's calls appear there, so a Codex
# used from elsewhere under-reads; a reading counts as stale after 24h (Claude: 6h).
# The same band engine and thresholds run on it, with its own state file.
#
# Bands: over (used up or running hot: cut model/effort, pin subagents down), normal
# (no effect), under (capacity that will be lost at reset: upgrade the model).
# Hysteresis keeps it from flapping: `over` enters at once; it leaves 30 minutes after its
# leave thresholds first hold (a remembered reading of 85% or more holds until the window
# resets or the projection falls with elapsed time, and a fresh window still waits out the
# 30 minutes; an `over` entered on pace in the week's first quarter is held until the projection
# takes over at 25% elapsed); `under` needs two qualifying evaluations 30 minutes apart and lasts only while its
# qualifying reading holds (the 5h window that justified it resetting ends it). Escape hatches:
# MEGAVIBE_ROUTER=0, or delete route-state.json.
# Missing, malformed or reset-window data is the normal band, so the router can only ever
# change today's behaviour on evidence. A reading older than 6h inside a live window still
# counts toward `over` (usage only grows inside a window) but never toward `under`. Exit status is always 0.
#
# Test seams: MEGAVIBE_USAGE_FILE, MEGAVIBE_USAGE_STATE, MEGAVIBE_NOW,
# MEGAVIBE_USER_SETTINGS, MEGAVIBE_CODEX_HOME, MEGAVIBE_CODEX_STATE. Tuning: MEGAVIBE_ROUTER_UP (model for `under`, default opus).
set -uo pipefail

MV="${MEGAVIBE_HOME:-$HOME/.megavibe}"
FILE="${MEGAVIBE_USAGE_FILE:-$MV/usage/claude.jsonl}"
STATE="${MEGAVIBE_USAGE_STATE:-$MV/usage/route-state.json}"
NOW="${MEGAVIBE_NOW:-$(date +%s 2>/dev/null)}"
SETTINGS="${MEGAVIBE_USER_SETTINGS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json}"
UP="${MEGAVIBE_ROUTER_UP:-opus}"
MODE="${1:-claude}"; PEEK=0; [ "${2:-}" = "--peek" ] && PEEK=1   # --peek: report, never advance the hysteresis state
CREDIT_DISPLAY=0
if [ "$MODE" = forecast ]; then
  for opt in "${@:2}"; do [ "$opt" != --credit-display ] || CREDIT_DISPLAY=1; done
fi
case "$MODE" in pace|forecast|sprint|sprint-advice|pick) PEEK=1 ;; esac   # display must never update routing state or trim history
FCMODE=0; case "$MODE" in forecast|sprint|redeemed) FCMODE=1 ;; esac          # modes that sample the longer Codex rollout history
FSTALE=""; SPRINT_BURST=0                                            # set by sprint mode only, never taken from the environment
SPRINT_FRESH=0; [ "$MODE" = sprint ] && [ "${_MEGAVIBE_SPRINT_FRESH:-}" = 1 ] && SPRINT_FRESH=1   # internal: sprint re-running itself past the Codex cache
PROVIDER="${MEGAVIBE_ROUTER_PROVIDER:-claude}"; STALE=21600
case "$MODE" in codex|codex-band) PROVIDER=codex ;; esac
if [ "$MODE" = windows ]; then   # which Claude windows Claude Code actually reports (statusline.sh records key names only)
  SHAPE="$MV/usage/claude-shape.json"
  [ -f "$SHAPE" ] && [ -r "$SHAPE" ] && command -v jq >/dev/null 2>&1 || { echo "windows: unknown (no statusline record yet)"; exit 0; }
  jq -r 'if type != "object" then "windows: unknown (no statusline record yet)" else
    . as $s | def has($k): ($s[$k] | type) == "array" and (($s[$k] | index("used_percentage")) != null);
    "windows: seven_day " + (if has("seven_day") then "reported" else "not reported" end)
      + ", five_hour " + (if has("five_hour") then "reported" else "not reported by Claude Code (the 5-hour condition of the router sees nothing)" end) end' "$SHAPE" 2>/dev/null \
    || echo "windows: unknown (unreadable statusline record)"
  exit 0
fi
if [ "$PROVIDER" = codex ]; then
  FILE=""; STATE="${MEGAVIBE_CODEX_STATE:-$MV/usage/codex-route-state.json}"; STALE=86400
fi
# Redemption marks: one append-only line {"t": epoch, "pk": peak before it, "st": {session: its last value before it}} per redeemed reset credit, written by `megavibe usage redeemed`
# (usage-route.sh redeemed [epoch]). A credit resets the weekly use but keeps the reset time, so without a mark the router
# keeps the old peak until the week ends. A mark counts only inside the weekly window it falls in. No marks file: no change.
MARKS_FILE="${MEGAVIBE_USAGE_MARKS:-$MV/usage/$PROVIDER-redeemed.jsonl}"
MARKS='[]'
if [ -f "$MARKS_FILE" ] && [ -r "$MARKS_FILE" ] && command -v jq >/dev/null 2>&1; then
  MARKS=$(tail -n 2000 "$MARKS_FILE" 2>/dev/null | jq -cR 'fromjson? | select(type == "object" and (.t | type) == "number" and .t > 0 and .t < 100000000000) | {t, pk: (.pk | if type == "number" and . >= 0 and . <= 1000 then . else null end), st: (.st | if type == "object" then with_entries(select((.value | type) == "number")) else {} end)}' 2>/dev/null \
    | jq -sc 'sort_by(.t) | reduce .[] as $m ([]; if length > 0 and $m.t - .[-1].t < 7200
                then .[-1].pk = ([.[-1].pk, $m.pk] | map(numbers) | max) | .[-1].st = (if .[-1].st == {} then $m.st else .[-1].st end) else . + [$m] end)' 2>/dev/null) || MARKS='[]'   # marks within 2 h of an earlier one are that credit: earliest time, highest peak, the earliest mark's last-values (a session first seen after the credit is not stale)
  [ -n "$MARKS" ] || MARKS='[]'
fi

# Codex rows in the history's shape ({t, sd:{p,r}, fh:{p,r}}) from the six (a time-bucketed sample for the forecast modes) most recently written rollout files
# of the last 8 days (by mtime, sorted over the whole list: a resumed session keeps appending to an old file).
# Bounded: at most 1 MB read per file, and the result is cached for 2 minutes (the hook runs on every Agent call).
# Every usable row is kept (a slice could drop the window's highest reading). Invalid evidence is dropped before it can count: a negative or non-numeric reading, a reading dated in the
# future; a window listed twice keeps the HIGHER usage, so entry order can never turn 95% into spare capacity.
# The last $2 lines that mention rate_limits from the last $1 bytes of each file named on stdin, in ONE process (a fork pair
# per file made hundreds of rollouts a multi-second scan); without perl, the per-file loop.
_rollout_tails() {
  if command -v perl >/dev/null 2>&1; then
    perl -e 'my ($nb, $nl) = @ARGV; while (my $f = <STDIN>) { chomp $f; next unless -f $f; open(my $h, "<", $f) or next; my $sz = -s $h; seek($h, $sz > $nb ? $sz - $nb : 0, 0); my @l = grep { index($_, q("rate_limits")) >= 0 } <$h>; splice(@l, 0, @l - $nl) if @l > $nl; print @l; close $h }' "$1" "$2" 2>/dev/null
  else
    while IFS= read -r f; do [ -f "$f" ] && tail -c "$1" "$f" 2>/dev/null | grep -a '"rate_limits"' | tail -n "$2"; done
  fi
}
# Sampling for the forecast modes: "mtime path" lines on stdin (any order). The pace needs the highest reading before each horizon and
# the highest now, so what matters is that every stretch of time is represented, not how many files there are. Files are bucketed by
# age relative to the newest file (10 minutes for the last 6 hours, 1 hour beyond), ranked inside their bucket newest first, and read
# in rank order (every bucket's newest, then every bucket's second newest, ...) until a total byte budget ($3, default 128 MB) or a
# time budget ($4, default 1.5 s, counted from after the list is read) runs out, but always at least 50 files; the read order is the horizon-edge buckets first, then every bucket in a low-discrepancy order, so a heavy history degrades to a coarser sample (every stretch of time thinner) and keeps the baselines. A slice with no rate_limits record is widened once, up to $1. Each file is read only
# from its tail, at most $1 bytes and at most budget / (files of rank 0) (at least 64 KB), keeping the last $2 lines that mention
# rate_limits. Without perl, the newest 400 files.
_rollout_sample() {
  if command -v perl >/dev/null 2>&1; then
    perl -MTime::HiRes=time -e 'my ($nb, $nl, $budget, $tmax) = @ARGV; my @f;
      while (<STDIN>) { chomp; push @f, [$1, $2] if /^(\d+) (.+)$/ }
      exit 0 unless @f;
      my $t0 = time;   # the clock starts after the list is in: a slow listing must not spend the reading time
      @f = sort { $b->[0] <=> $a->[0] } @f; my $top = $f[0][0]; my (%cnt, @r);
      my $bk = sub { my $age = shift; $age < 21600 ? int($age / 600) : 36 + int(($age - 21600) / 3600) };
      for my $x (@f) { my $b = $bk->($top - $x->[0]); push @r, [$cnt{$b}++, $x->[0], $x->[1], $b] }
      my $per = int($budget / (scalar(keys %cnt) || 1)); $per = 65536 if $per < 65536; $per = $nb if $per > $nb;
      # read order, so that running out of budget coarsens coverage instead of losing a stretch of time: first the newest
      # two files of the buckets around the 6 h, 24 h and 7 d horizons (the baselines of the paces) and of the newest bucket,
      # then every bucket\x27s newest file in a low-discrepancy order over the buckets, then the next ranks the same way
      my %pri = (0 => 1); for my $a (21600, 86400, 604800) { my $b = $bk->($a); for my $d (-1, 0, 1) { $pri{$b + $d} = 1 if exists $cnt{$b + $d} } }
      my $lds = sub { my $v = $_[0] * 0.6180339887; $v - int($v) };
      @r = sort { my ($ca, $cb) = (($pri{$a->[3]} && $a->[0] <= 1) ? 0 : $a->[0] == 0 ? 1 : 2, ($pri{$b->[3]} && $b->[0] <= 1) ? 0 : $b->[0] == 0 ? 1 : 2);
                  $ca <=> $cb or ($ca == 2 ? $a->[0] <=> $b->[0] : 0) or $lds->($a->[3]) <=> $lds->($b->[3]) or $b->[1] <=> $a->[1] } @r;
      my $used = 0;
      my $n = 0;
      for my $x (@r) { last if $n >= 50 and (time - $t0 > $tmax or $used >= $budget); my $f = $x->[2]; next unless -f $f; open(my $h, "<", $f) or next; $n++;
        my $sz = -s $h; my $want = $sz < $per ? $sz : $per; seek($h, $sz - $want, 0); $used += $want;
        my @l = grep { index($_, q("rate_limits")) >= 0 } <$h>;
        if (!@l and $want < $sz and $want < $nb and ($used < $budget or $n <= 50)) { my $w2 = $sz < $nb ? $sz : $nb; seek($h, $sz - $w2, 0); $used += $w2 - $want; @l = grep { index($_, q("rate_limits")) >= 0 } <$h> }   # a slice with no record (long tool output after it) is widened once
        splice(@l, 0, @l - $nl) if @l > $nl; print @l; close $h }' "$1" "$2" "${MEGAVIBE_ROLLOUT_BUDGET:-134217728}" "${MEGAVIBE_ROLLOUT_SECONDS:-1.5}" 2>/dev/null
  else
    sort -rn | head -n 400 | cut -d' ' -f2- | _rollout_tails "$1" "$2"
  fi
}
codex_row() {
  local root="${MEGAVIBE_CODEX_HOME:-${CODEX_HOME:-$HOME/.codex}}/sessions" f cache="$MV/usage/codex-row.cache" nf=6 nl=200 nb=1048576
  # the forecast needs 24 h of readings: a probe (or any codex exec) writes one rollout file per call, so six files are only about 3 h and the forecast samples the last 8 days by time bucket (see _rollout_sample)
  [ "$FCMODE" != 1 ] || { nl=3000 nb=16777216; cache="$MV/usage/codex-row-forecast.cache"; }
  [ -d "$root" ] || return 0
  # The cache is skipped when a test pins the clock (MEGAVIBE_NOW): fixtures change between calls. It is also
  # skipped for the sprint decision inside the window (SPRINT_FRESH): a reading written since must count.
  if [ -z "${MEGAVIBE_NOW:-}" ] && [ "$SPRINT_FRESH" != 1 ] && [ -f "$cache" ] && [ ! -L "$cache" ]; then
    local at; at=$(head -n 1 "$cache" 2>/dev/null)
    # a cached window that has since reset is no evidence of the new one: the cache is dropped at once, not after 2 minutes
    case "$at" in ''|*[!0-9]*) ;; *) if [ "$((NOW - at))" -ge 0 ] && [ "$((NOW - at))" -lt 120 ] \
        && { { [ "$(tail -n +2 "$cache" 2>/dev/null | head -c 2 | tr -d '[:space:]')" = "" ] && [ "$((NOW - at))" -lt 15 ]; } || tail -n +2 "$cache" 2>/dev/null | jq -e --argjson now "$NOW" '(map(.sd.r? // 0) | max) > $now' >/dev/null 2>&1; }; then tail -n +2 "$cache" 2>/dev/null; return 0; fi ;; esac
  fi
  local -a sf; if stat -c %Y / >/dev/null 2>&1; then sf=(-c '%Y %n'); else sf=(-f '%m %N'); fi
  # `find -exec ... +` runs the command once per chunk, so sorting INSIDE it (ls -t) is only right per chunk:
  # print "mtime path" per file and sort the whole list instead.
  local rows
  rows=$(perl -e 'alarm 3; exec @ARGV' find -H "$root" -type f -name 'rollout-*.jsonl' -mtime -8 -exec stat "${sf[@]}" {} + 2>/dev/null \
    | if [ "$FCMODE" = 1 ]; then _rollout_sample "$nb" "$nl"; else sort -rn | head -n "$nf" | cut -d' ' -f2- | _rollout_tails "$nb" "$nl"; fi \
    | jq -cR --argjson now "$NOW" 'fromjson? | select(type == "object") | (.payload.rate_limits? // null) as $rl
      | select(($rl | type) == "object" and (($rl.limit_id // "codex") == "codex"))
      | ((.timestamp? // "") | tostring | sub("\\.[0-9]+"; "") | try fromdateiso8601 catch 0) as $t
      | select($t <= $now + 300)
      | {t: $t}
        + (reduce ([$rl.primary?, $rl.secondary?][]
                   | select(type == "object" and (.used_percent | type) == "number" and .used_percent >= 0 and .used_percent <= 1000 and (.resets_at | type) == "number")
                   | {key: (if .window_minutes == 10080 then "sd" elif .window_minutes == 300 then "fh" else empty end), value: {p: .used_percent, r: ((.resets_at / 60 | floor) * 60)}}) as $e
             ({}; .[$e.key] = (if .[$e.key] == null or $e.value.p > .[$e.key].p then $e.value else .[$e.key] end)))
      | select(length > 1)' 2>/dev/null \
    | jq -sc 'select(length > 0) | sort_by(.t)' 2>/dev/null)
  # An empty result is cached too (an API-key login has rollouts and no rate_limits: do not re-walk the tree on every call).
  if [ -z "${MEGAVIBE_NOW:-}" ] && [ "$MODE" != sprint ] && { [ ! -e "$cache" ] || [ -f "$cache" ]; } && mkdir -p "$MV/usage" 2>/dev/null; then
    { printf '%s\n' "$NOW"; printf '%s\n' "$rows"; } > "$cache.$$" 2>/dev/null && mv -f "$cache.$$" "$cache" 2>/dev/null || rm -f "$cache.$$" 2>/dev/null
  fi
  [ -n "$rows" ] && printf '%s\n' "$rows"
  return 0
}

none() {   # no evidence: the normal band, in the shape of the mode asked for
  # Sprint, Codex: an EMPTY cached read (written moments ago, before any reading existed) must not hide readings written
  # since: look once more past the cache (the re-run is marked, so it cannot recurse).
  if [ "$MODE" = sprint ] && [ "$PROVIDER" = codex ] && [ "$SPRINT_FRESH" != 1 ] && [ -z "${MEGAVIBE_NOW:-}" ] && [ "${CODEX_CACHED:-0}" = 1 ]; then
    fresh=$(_MEGAVIBE_SPRINT_FRESH=1 MEGAVIBE_ROUTER_PROVIDER=codex bash "$0" sprint 2>/dev/null)
    case "$fresh" in codex\|*) printf '%s\n' "$fresh"; exit 0 ;; esac
  fi
  case "$MODE" in advisory) ;; status-pace) printf 'normal||||||%s||||||\n' "$PROVIDER" ;; pace) printf '%s||||||\n' "$PROVIDER" ;; forecast) printf '%s|||||||||||unavailable|unavailable||missing\n' "$PROVIDER" ;; sprint) printf '%s|-||||||||\n' "$PROVIDER" ;; sprint-advice) ;; band|codex-band) echo normal ;; status) echo 'normal|||||' ;; balance) echo '-|' ;; pick) echo '- no usage reading (jq or the clock unavailable)' ;; *) printf 'normal|||\n' ;; esac
  exit 0
}
# Pace has no routing fallback: without jq it is silent, and never blocks a caller.
case "$MODE" in pace|forecast|sprint-advice|sprint-render) command -v jq >/dev/null 2>&1 || exit 0 ;; esac
command -v jq >/dev/null 2>&1 || { { [ "$MODE" = advisory ] && exit 0; [ "$MODE" = band ] && { echo normal; exit 0; }; none; }; }
case "$NOW" in ''|*[!0-9]*) { [ "$MODE" = advisory ] && exit 0; [ "$MODE" = band ] && { echo normal; exit 0; }; none; } ;; esac

# The decision engine selects the window exactly as status always has. Only then
# sort its observations for a display rate; never pick a second window by timestamp.
emit_pace() {
  LC_ALL=C jq -r --arg provider "$PROVIDER" --argjson now "$NOW" --argjson stale "$STALE" --argjson decision "$DECISION" '
    def sec: if . > 100000000000 then . / 1000 else . end;
    def rounded: . * 1000 | round / 1000;
    def blank: [$provider, "", "", "", "", "", ""];
    $decision.wk as $w | ($decision.mx.sd.r // 0) as $reset
    | [ .[] | select(type == "object")
        | select((.t | type) == "number" and (.sd.p? | type) == "number" and (.sd.r? | type) == "number")
        | {t, p: .sd.p, r: (.sd.r | sec)}
        # Compare to the selected epoch, not the previous sample: jitter cannot chain
        # unrelated windows together. Three minutes accommodates second/minute rounding.
        | select((.r - $reset | fabs) <= 180)
        | select(.t > 0 and .t <= $now and .t >= $reset - 604800 and .p >= 0 and .p <= 1000) ]
    | sort_by(.t)
    # Keep duplicate timestamps until after checking for drops. A drop anywhere in
    # the retained window makes its recent trend unreliable, even after a recovery.
    | reduce .[] as $x ({first: null, last: null, reliable: true};
        if .last != null and $x.p < .last.p then .reliable = false else . end
        | if (.first == null or .first.t == $x.t) and $x.t >= $now - 21600 then .first = $x else . end
        | .last = $x)
    | .first as $first | .last as $last | .reliable as $reliable
    | if $w == null or $last == null then blank
      elif $w.stale or $now - $last.t > $stale or $reset <= $now or $reset > $now + 604800 then blank
      else ($reset - $now) as $rem | (604800 - $rem) as $elapsed
        # A remembered maximum or a differing jitter sample is not a dated anchor
        # for the selected usage. Suppress the recent estimate if it cannot agree.
        | (if $reliable and $first != null and $last.t - $first.t >= 7200 and $last.p == $w.used
           then ($last.p - $first.p) * 86400 / ($last.t - $first.t) else null end) as $rate
        | [$provider, $w.used, ($elapsed / 6048 | rounded),
           (if $elapsed >= 30240 then ($w.used * 604800 / $elapsed | rounded) else "" end),
           (if $rate != null then ($rate | rounded) else "" end),
           (if $rate != null then ($last.p + $rate * ($reset - $last.t) / 86400 | rounded) else "" end),
           ($rem / 86400 | rounded)]
      end | map(tostring) | join("|")
  ' <<<"$HISTORY" 2>/dev/null
}

# the target is a whole number from 1 to 999, else 95
TARGET=95; case "${MEGAVIBE_USAGE_TARGET:-}" in ""|*[!0-9]*|0*) ;; *) [ "${#MEGAVIBE_USAGE_TARGET}" -le 4 ] && [ "$MEGAVIBE_USAGE_TARGET" -le 999 ] && TARGET=$MEGAVIBE_USAGE_TARGET ;; esac
# the sprint target is a whole number from 1 to 99, else 99; the sprint window a whole number of hours from 1 to 24, else 4
STARGET=99; case "${MEGAVIBE_SPRINT_TARGET:-}" in ""|*[!0-9]*|0*) ;; *) [ "${#MEGAVIBE_SPRINT_TARGET}" -le 2 ] && STARGET=$MEGAVIBE_SPRINT_TARGET ;; esac
SHOURS=4; case "${MEGAVIBE_SPRINT_HOURS:-}" in ""|*[!0-9]*|0*) ;; *) [ "${#MEGAVIBE_SPRINT_HOURS}" -le 2 ] && [ "$MEGAVIBE_SPRINT_HOURS" -le 24 ] && SHOURS=$MEGAVIBE_SPRINT_HOURS ;; esac
# Forecast prefix plus actual budget and quality fields; sprint returns only the original six-field payload.
# Ordinary pace uses elapsed-window consumption; sprint preserves trailing horizons and burst checks.
# FSTALE tightens sprint freshness; TARGET is whatever the caller measures against.
emit_forecast() {
  LC_ALL=C jq -r --argjson now "$NOW" --argjson stale "${FSTALE:-$STALE}" --argjson burst "${SPRINT_BURST:-0}" --argjson decision "$DECISION" --argjson target "$TARGET" --argjson marks "$MARKS" '
    . as $all
    | def sec: if . > 100000000000 then . / 1000 else . end;
    def r1: . * 10 | round / 10 | if . == 0 then 0 else . end;
    $decision.wk as $w | ($decision.mx.sd.r // 0) as $reset
    | [ $all[] | select(type == "object")
        | select((.t | type) == "number" and (.sd.p? | type) == "number" and (.sd.r? | type) == "number")
        | {t, p: .sd.p, r: (.sd.r | sec), sid: (.sid // "")}
        | select(.t > 0 and .t <= $now and .p >= 0 and .p <= 1000 and .r > 0 and .r <= $now + 608400) ] as $rowsA
    | ($rowsA | map(.r) | unique) as $ru
    | ($ru | reduce .[] as $x ({prev: null, rep: null, m: {}}; if .prev != null and $x - .prev <= 180 then .m[($x | tostring)] = .rep | .prev = $x else .rep = $x | .m[($x | tostring)] = $x | .prev = $x end) | .m) as $rkm   # chains of resets within 3 minutes of each other are one window
    | ($rowsA | map(. + {rk: $rkm[(.r | tostring)]})) as $rowsA
    | ($rkm[($reset | tostring)] // null) as $selk
    | ([ $rowsA[] | select((.r - $reset | fabs) <= 180 and .t >= $reset - 604800) ] | sort_by(.t)) as $rows
    # the latest redemption mark of the selected window: the sprint burst and the window-average fallback count from it,
    # with the same rule for sessions that have not refreshed since it
    | ([$marks[] | select(.t > $reset - 604800 and .t <= $reset and .t <= $now)] | max_by(.t)) as $mkr | ($mkr.t // null) as $mkw
    | (if $mkw == null then $rows else ([ $rows[] | select(.t >= $mkw) ] | (reduce .[] as $x ({fl: {}, out: []}; (($x.sid // "") as $s | (($mkr.st // {}))[$s] // null) as $v | if $v == null or (.fl[($x.sid // "")] != null and $x.t >= .fl[($x.sid // "")]) or ($x | .p) < $v or ($x.t > $mkw + 900 and ($x | .p) != $v) then .fl[($x.sid // "")] = (.fl[($x.sid // "")] // $x.t) | .out += [$x] else . end)) | .out) end) as $rowsB
    | (if $w == null or ($rowsB | length) == 0 or $w.stale or $reset <= $now or $reset > $now + 604800 + 600 or $now - ($rowsB | last | .t) > $stale then "|||||"
      else
        ($rowsB | last) as $last
        | (($reset - $now) / 3600) as $left
        | def trailing($h):
            ($now - $h * 3600) as $t0
            | [ $rowsA | group_by(.rk)[]
                | . as $rw | ($rw | map(.r) | max) as $wr | ($wr - 604800) as $wst
                | select(.[0].rk == $selk or $wr <= $reset - 604800 + 180)   # the selected window and the ones before it; a concurrent other window (another account) is not summed in
                | select($wr > $t0)   # a window that ended before the horizon began used nothing inside it (a late-logged row of it is no use)
                # A redemption mark splits its window: each part after a mark counts from its first reading (a credit need
                # not go to 0), from readings of sessions that have refreshed since the mark (the same rule as the router).
                # No mark: one part, the whole window, exactly as before.
                | ([$marks[] | select(.t > $wst and .t <= $wr and .t <= $now)] | sort_by(.t)) as $mko | ($mko | map(.t)) as $mks
                | ([$wst] + $mks) as $starts
                | range(0; $starts | length) as $j
                | $starts[$j] as $ws | (if $j + 1 < ($starts | length) then $starts[$j + 1] else 1e18 end) as $we
                | ([ $rw[] | select(($j == 0 or .t >= $ws) and .t < $we) ] | if $j == 0 then . else (sort_by(.t) | (reduce .[] as $x ({fl: {}, out: []}; (($x.sid // "") as $s | (($mko[$j - 1].st // {}))[$s] // null) as $v | if $v == null or (.fl[($x.sid // "")] != null and $x.t >= .fl[($x.sid // "")]) or ($x | .p) < $v or ($x.t > $ws + 900 and ($x | .p) != $v) then .fl[($x.sid // "")] = (.fl[($x.sid // "")] // $x.t) | .out += [$x] else . end)) | .out) end) as $rs
                | select(($rs | length) > 0)
                | [ $rs[] | select(.t >= $t0) ] as $in
                | [ $rs[] | select(.t < $t0) ] as $bfr | ($bfr | map(.p)) as $bf | (if ($bf | length) > 0 then ($bf | max) else null end) as $bm
                | select(($in | length) > 1 or ($bf | length) > 0 or $ws >= $t0)   # a lone reading of an older window is no baseline
                | select(($in | length) > 0)
                | (if $bm != null then $bm elif $ws >= $t0 and $j == 0 then 0 else ($rs | (map(.t) | min) as $t1 | map(select(.t == $t1) | .p) | max) end) as $sv   # a part after a mark counts from its first reading (a credit need not go to 0)
                # the use counts over the horizon (or since the window start): a stretch with no rows is a stretch with no session open, not evidence of uniform use
                | { used: ([($rs | map(.p) | max) - $sv, 0] | max),
                    first: (if $bm != null then ([$t0, $ws] | max) elif $ws >= $t0 then $ws else ($in | map(.t) | min) end) } ] as $g
            | if ($g | length) == 0 then null
              else (($now - ($g | map(.first) | min)) / 3600) as $span
                | if $span >= 1 then (($g | map(.used) | add) / $span) else null end
              end;
        (if $burst == 1 then trailing(6) else null end) as $r6
        | (if $burst == 1 then trailing(24) else null end) as $r24 | trailing(168) as $r7
        | (if $mkw != null then (($now - $mkw) / 3600) else ((604800 - ($reset - $now)) / 3600) end) as $el
        | ((if $mkw != null then ($w.used - ($rowsB[0].p // 0)) else $w.used end) / ([$el, 1] | max)) as $wk   # a first-minute reading counts as an hour: no history is no pace, but the window average is a floor (after a mark: the rise since its first counted reading)
        | (if $burst == 0 then {v: $wk, b: "elapsed-window"}
           elif $r6 != null and $r24 != null then {v: (0.6 * $r6 + 0.4 * $r24), b: "6h+24h"}
           elif $r6 != null then {v: $r6, b: "6h"}
           elif $r24 != null then {v: $r24, b: "24h"}
           elif $r7 != null then {v: $r7, b: "7d"}
           elif $wk != null then {v: $wk, b: "week"} else null end) as $pc0
            # Sprint mode only: a rise of 2 points or more inside the last 90 minutes, over whatever span (the blended
            # paces need a span of an hour and miss a burst that has just started, which is what a session spending
            # in the sprint looks like), raises the pace to that rate.
            | (if $burst == 1 and $pc0 != null then
                 # Conservative sprint pace. Whole-percent readings: a displayed rise of r points can be anywhere from r-1
                 # to r+1, so every rise of 2 points or more (a single one-point tick is noise: the statusline writes a row
                 # on every whole-percent change) from a reading in the 90 minutes before the NEWEST reading to
                 # that reading is rated (r+1) over the time since the lower reading, floored at 30 minutes, whatever came before it (an earlier dip does not switch this
                 # off) and however long ago the newest reading was taken (the evidence ages with new readings only).
                 # the reading just before the newest counts whatever its age: after an idle gap the first new reading can carry a jump
                 # Equal repeat readings at the current level do not erase a burst: the rise is measured to the FIRST reading
                 # at that level (the trailing run of equal readings starts there) and counts while that reading is recent.
                 # Order is by position, not by time: two rows in the same second (two sessions writing) keep their order.
                 # The rise is rated over the time from the LOWER reading to NOW (floored at 30 minutes), so a steady climb
                 # is not read as a burst by pairing a tick with the heartbeat row just after the previous one (a 30-minute floor: whole-percent readings make a shorter span meaningless).
                 # EVERY recent endpoint counts, not only the newest level: each row of the last 90 minutes is a possible high, paired with
                 # every earlier row within 90 minutes of it (and with the row just before it, whatever its age), so a one-point follow-up
                 # after a surge (80, 93, then 94) cannot move the endpoint away from the evidence. The highest rate wins.
                 ([range(0; $rowsB | length) as $hi | $rowsB[$hi] as $H | select($H.t >= $now - 5400)
                   | range(0; $hi) as $lo | $rowsB[$lo] as $L
                   | select(($H.t - $L.t) <= 5400 or $lo == $hi - 1)
                   | select(($H.p - $L.p) >= 2)
                   | (($H.p - $L.p + 1) / (([($now - $L.t), 1800] | max) / 3600))] | max)
               else null end) as $rb
            | (if $rb != null and $rb > $pc0.v then {v: $rb, b: ($pc0.b + "+burst")} else $pc0 end) as $pc
            | if $pc == null then "|||||"
              else ([$pc.v, 0] | max) as $rate
                # The sprint projects from the newest reading, not from now: usage between the two is not in any reading.
                | (if $burst == 1 then (($reset - $last.t) / 3600) else $left end) as $span
                | ($w.used + $rate * $span) as $fc
                | [($rate * 1000 | round / 1000),
                   # the sprint rounds the forecast up and the spare down: a margin must not be rounded into existence
                   (if $burst == 1 then ([$fc, 999] | min | . * 10 | ceil / 10) else ([$fc, 999] | min | r1) end),
                   (if $burst == 1 then ($target - $fc | . * 10 | floor / 10) else ($target - $fc | r1) end),
                   (if $left > 0 then
                      # the sprint starts from the estimated use NOW (the newest reading plus the pace since it) and rounds down
                      (if $burst == 1 then ($w.used + $rate * (([($now - $last.t), 0] | max) / 3600)) else $w.used end) as $cur
                      | [($target - $cur) / $left, 0] | max | . * 100 | (if $burst == 1 then floor else round end) / 100
                    else 0 end), $pc.b,
                   (if $r7 != null then ([$w.used + $r7 * $left, 999] | min | r1) else "" end)]
                | map(tostring) | join("|")
              end
      end ) as $forecast
    | if $burst == 1 then $forecast
      else
        # A credit can be partial. The decision validates freshness and remembers
        # accepted sessions even after their refresh rows leave the pace history.
        # Neither the mark nor rejected pre-credit values establish a balance.
        ($w != null and ($w.stale | not)
          and ($mkw == null or ($decision.mx.sd.mk == $mkw and (($decision.mx.sd.fl // {}) | length) > 0))
          and $reset > $now and $reset <= $now + 605400) as $fresh
        | (if $fresh then ([($target - $w.used), 0] | max) else null end) as $points
        | (if $fresh then ($reset - $now) / 86400 else null end) as $days
        | ($mkw != null or any($rowsA[]; .rk != $selk and .r > $reset - 604800 + 180 and .t < ($rows[0].t // 0))) as $restarted
        | (if $forecast == "|||||" then "unavailable"
           elif $now - ($reset - 604800) < 86400 and ($restarted | not) then "unreliable-early-window"
           else "estimate" end) as $quality
        | $forecast + "|" + ([$points, $days, (if $days != null then $points / $days else null end),
            $quality, (if $fresh then "fresh" else "unavailable" end),
            $decision.five_hour.used, (if $decision.five_hour == null then "missing" elif $decision.five_hour.stale then "stale" else "fresh" end)]
            | map(if . == null then "" else tostring end) | join("|"))
      end
  ' <<<"$HISTORY" 2>/dev/null
}

# Optional display only. Read validated saved credits; never import observations,
# write receipts, or use credit metadata in the weekly forecast or bands (pick_line counts a lapsing credit, read-only).
credit_forecast_text() {
  local directory="${MEGAVIBE_QUOTA_DIR:-$MV/personal/quota-resets}" helper credits deadline expiry stamp rate used reset
  case "$directory" in \~) directory="$HOME" ;; \~/*) directory="$HOME/${directory#\~/}" ;; esac
  [ -d "$directory" ] || return 0
  helper="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/quota-resets.sh"
  credits=$(MEGAVIBE_NOW="$NOW" bash "$helper" list 2>/dev/null) || return 0
  deadline=$(jq -er --arg provider "$PROVIDER" --argjson now "$NOW" --argjson decision "$DECISION" '
    [.credits[] | select(.provider == $provider and .window == "weekly" and .status == "available")
      | .expires_at | select(. > $now and . < $decision.mx.sd.r)] | min
    | select(. != null) | [., strftime("%Y-%m-%d %H:%M:%S UTC")] | join("|")
  ' <<<"$credits" 2>/dev/null) || return 0
  IFS='|' read -r expiry stamp <<<"$deadline"
  IFS='|' read -r rate _ <<<"$FC"
  IFS='|' read -r used reset < <(jq -r '[.wk.used, .mx.sd.r] | join("|")' <<<"$DECISION")
  LC_ALL=C awk -v who="$PROVIDER" -v now="$NOW" -v end="$expiry" -v stamp="$stamp" -v reset="$reset" -v used="$used" -v rate="$rate" '
    function number(x) { return x ~ /^[0-9]+([.][0-9]+)?$/ }
    BEGIN {
      known = number(rate) && number(used)
      projected = used + rate * (end - now) / 3600
      forecast = sprintf("%.1f", projected > 999 ? 999 : projected); sub(/[.]0$/, "", forecast)
      printf "%s credit-deadline forecast: %s by %s (in %.1f h)", (who == "codex" ? "Codex" : "Claude"), (known ? "~" forecast "%" : "unknown"), stamp, (end - now) / 3600
      if (known) printf " at %s pts/h", rate
      printf "; 99%% point "
      if (!known) printf "unknown"
      else if (used >= 99) printf "already reached"
      else if (rate == 0) printf "not reached at current pace"
      else {
        at = now + (99 - used) / rate * 3600
        printf "in %.1f h%s", (at - now) / 3600, (at > reset ? " (after credit deadline and week end)" : at > end ? " (after credit deadline)" : "")
      }
      printf "\n"
    }'
}

# one advice sentence from a sprint row held in $p (provider) $hl $u $fc $spare $spend $fhu
sprint_sentence() {
  LC_ALL=C awk -v who="$p" -v hl="$hl" -v u="$u" -v fc="$fc" -v spare="$spare" -v spend="$spend" -v fhu="${fhu:-}" -v t="$STARGET" -v ot="$TARGET" 'BEGIN {
    printf "usage sprint: %s weekly window resets in %s h at %d%% used, recent-pace forecast ~%d%%: about %s points spare to %d%% (%s points per hour from now, for the whole account, would reach it; both are estimates from whole-percent readings, so count each unit'"'"'s own cost against the spare points)%s. ", (who == "codex" ? "Codex" : "Claude"), hl, u, fc, spare, t, spend, (fhu ~ /^[0-9]+([.][0-9]+)?$/ ? sprintf("; its five-hour window is projected at %s%% (used plus its recent climb, continued through the reading age and a 30-minute unit), and a unit must fit that too with one point in reserve there as well", fhu) : "")
    printf "End-of-window exception: put this subscription'"'"'s top model tier on the hardest open work (for that work only, this outranks an over band'"'"'s advice to pin models down) for as long as `%s` reports sprint for this subscription, keep one point of the spare in reserve, keep each unit to about 30 minutes or less (the horizon the projections cover) and re-read it before the next unit; inside this window %d%% replaces the %d%% target for this subscription only. ", "megavibe usage sprint", t, ot
    printf "Mechanical work stays on cheap models; the 100%% backstop and the review floor are unchanged.\n" }'
}
if [ "$MODE" = sprint-render ]; then
  # Advice rendered from sprint rows on stdin (one `usage-route.sh sprint` line per provider), with no second read: a row appended to the
  # history between a caller's read and its advice cannot leave the advice stale against the rows it printed.
  [ "${MEGAVIBE_SPRINT:-1}" != 0 ] || exit 0
  while IFS='|' read -r p st hl u fc spare spend _ _ fhu; do
    case "$p" in claude|codex) ;; *) continue ;; esac
    [ "$st" = sprint ] || continue
    sprint_sentence
  done
  exit 0
fi

if [ "$MODE" = sprint-advice ]; then
  # One sentence per subscription in the sprint state. Advice for the session; nothing here changes a band,
  # the launch model or the balance preference.
  [ "${MEGAVIBE_SPRINT:-1}" != 0 ] || exit 0
  for p in claude codex; do
    # each provider's call is bounded on its own (2 s); one that cannot run or times out is reported as unknown,
    # never as "not sprinting", so a slow Codex read cannot hide that Claude's sprint ended (or the reverse)
    pf=$(mktemp "${TMPDIR:-/tmp}/usage-sprint-adv.XXXXXX" 2>/dev/null) || pf=""
    # the temp file goes away on any exit, including the caller's outer alarm (SIGALRM), term or interrupt
    trap '[ -z "${pf:-}" ] || rm -f "$pf"; exit 142' ALRM TERM INT HUP
    pp=""; st=""
    if [ -n "$pf" ] && command -v perl >/dev/null 2>&1 && ( MEGAVIBE_ROUTER_PROVIDER=$p perl -e 'alarm 2; exec @ARGV' bash "$0" sprint >"$pf" 2>/dev/null </dev/null; exit $? ) 2>/dev/null; then
      IFS='|' read -r pp st hl u fc spare spend _ _ fhu <"$pf" || true
    fi
    [ -z "$pf" ] || rm -f "$pf"
    if [ "${pp:-}" != "$p" ]; then printf 'usage sprint-unknown: %s\n' "$([ "$p" = codex ] && echo Codex || echo Claude)"; continue; fi
    [ "${st:-}" = sprint ] || continue
    sprint_sentence
  done
  exit 0
fi

# The per-unit pick, shared by `pick` and `balance`: one line side|room|reason|claude text|codex text.
#   side   claude or codex; - only when neither side has a fresh weekly reading
#   room   1 when the picked side has room for optional work (below the target, points left per day > 0, five-hour
#          window below 85% or not reported), else 0
# Rule, in order, among the sides with a fresh weekly reading (a stale or missing one is unknown, never spare):
#   1. only one readable: that one (the reason says the other is unknown)
#   2. hard backstop: a side at or over 100% is not picked while the other is below 100%
#   3. a side whose five-hour window is at 85% or more, or stale, is not picked while the other's is fine and the other
#      has at least one actual point left per day, credit not counted (a hot five-hour window clears within hours; a
#      nearly full week does not)
#   4. the side with more points left per day: (target - used + credit) / days left to its reset, signed, so a
#      side over the target ranks below one under it. credit: a reset credit for that weekly window that lapses
#      before the reset (quota-resets.sh list, status available) is use-it-or-lose-it capacity; it counts as the
#      used percent now, what redeeming it now would return (later spending could make it worth more; the pick counts
#      only what is certain, and one credit, since a second one returns nothing until use rises again)
#   5. no points left per day on either side, credits counted (a lapsing credit is capacity, so a side over the target
#      with one is not "over" here), or a tie (within 1e-9 relative): the lower forecast (both known), else the lower used, else Claude
#   6. a side ranked first only by its credit (at or over the target) has no room until the owner redeems the credit: the
#      unit goes to the other side when that one has room (below the target and 100%, actual points left, five-hour window
#      fine), and the reason says "redeem the <side> credit to use it"; otherwise it stays, with the same hint
# Equal unit costs: a caller with an expensive unit still checks cost and reserve in that window.
# Reads the two forecast rows into $c and $x first (read_rows), so a caller that also renders them reads each once.
read_rows() {
  c=$(MEGAVIBE_ROUTER_PROVIDER=claude bash "$0" forecast 2>/dev/null)
  x=$(MEGAVIBE_ROUTER_PROVIDER=codex bash "$0" forecast 2>/dev/null)
}
pick_line() {
  local credits=""
  local qd="${MEGAVIBE_QUOTA_DIR:-$MV/personal/quota-resets}"
  case "$qd" in \~) qd="$HOME" ;; \~/*) qd="$HOME/${qd#\~/}" ;; esac
  if [ -d "$qd" ]; then
    # bounded: balance runs inside the advisory hook; a helper that does not answer in 3 s counts no credit
    credits=$(MEGAVIBE_NOW="$NOW" perl -e 'alarm 3; exec @ARGV' bash "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/quota-resets.sh" list 2>/dev/null </dev/null \
      | jq -r '.credits[]? | select(.window == "weekly" and .status == "available" and (.provider == "claude" or .provider == "codex") and (.expires_at | type) == "number") | "credit|\(.provider)|\(.expires_at)"' 2>/dev/null) || credits=""
  fi
  LC_ALL=C awk -F'|' -v target="$TARGET" -v now="$NOW" '
  function num(v) { return v ~ /^[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$/ }   # jq prints a tiny days_left as 3.4e-05
  function label(s) { return s == "codex" ? "Codex" : "Claude" }
  # room for work without redeeming anything: below the target and 100%, actual points left per day, five-hour window fine
  function hasroom(s) { return (ok[s] && used[s] < target && used[s] < 100 && act[s] > 0 && fhok[s]) ? 1 : 0 }
  $1 == "credit" { if (num($3)) { n = ++nexp[$2]; cexp[$2, n] = $3 + 0 }; next }
  $1 == "claude" || $1 == "codex" {
    s = $1; seen[s] = 1
    ok[s] = ($13 == "fresh" && num($2) && num($10) && $10 > 0)
    used[s] = $2 + 0; days[s] = $10 + 0; p9[s] = $9 + 0; p11[s] = $11; fc[s] = (num($4) ? $4 + 0 : ""); fh[s] = $14; fhs[s] = $15
    fhok[s] = ($15 == "missing" || ($15 == "fresh" && num($14) && $14 < 85))
  }
  END {
    for (i = 0; i < 2; i++) {
      s = (i == 0 ? "claude" : "codex")
      cr[s] = 0
      if (ok[s]) { for (k = 1; k <= nexp[s]; k++) if (cexp[s, k] > now && cexp[s, k] < now + days[s] * 86400) { cr[s] = used[s]; break } }
      # the router own unrounded points/day where it has one (under the target), else signed from used and days
      ppd[s] = !ok[s] ? 0 : ((num(p11[s]) && p9[s] > 0) ? p11[s] + cr[s] / days[s] : (target - used[s] + cr[s]) / days[s])
      # actual points left per day, without the credit (redeeming it is a manual step), computed directly: no float residue
      act[s] = !ok[s] ? 0 : ((num(p11[s]) && p9[s] > 0) ? p11[s] + 0 : (target - used[s]) / days[s])
      if (!ok[s]) txt[s] = label(s) ": no fresh reading (unknown)"
      else {
        txt[s] = sprintf("%s %s%% used, %.2f days left, %.2f points/day to %s%%", label(s), used[s], days[s], ppd[s], target)
        if (cr[s] > 0) txt[s] = txt[s] sprintf(" (incl. a reset credit lapsing before the reset, counted as %s points)", used[s])
        if (fc[s] != "") txt[s] = txt[s] sprintf(", forecast ~%s%%", fc[s])
        if (fhs[s] == "fresh" && num(fh[s])) txt[s] = txt[s] sprintf(", five-hour %s%%", fh[s])
        else if (fhs[s] == "stale") txt[s] = txt[s] ", five-hour stale"
      }
    }
    if (!ok["claude"] && !ok["codex"]) { printf "-|0|no fresh weekly reading for either subscription|%s|%s\n", txt["claude"], txt["codex"]; exit }
    if (ok["claude"] != ok["codex"]) { p = ok["claude"] ? "claude" : "codex"; why = "only readable side; " (p == "claude" ? "Codex" : "Claude") " is unknown" }
    else if ((used["claude"] >= 100) != (used["codex"] >= 100)) { p = used["claude"] >= 100 ? "codex" : "claude"; why = "backstop: " (p == "claude" ? "Codex" : "Claude") " is at or over 100%" }
    else if (fhok["claude"] != fhok["codex"] && act[fhok["claude"] ? "claude" : "codex"] >= 1) { p = fhok["claude"] ? "claude" : "codex"; why = "the other side'"'"'s five-hour window is at 85% or more, or stale" }
    else {
      d = ppd["claude"] - ppd["codex"]
      # equal within float noise (two divisions of the same budget) is a tie, decided by the forecast
      tol = 1e-9 * ((ppd["claude"] < 0 ? -ppd["claude"] : ppd["claude"]) + (ppd["codex"] < 0 ? -ppd["codex"] : ppd["codex"]))
      if ((ppd["claude"] > 0 || ppd["codex"] > 0) && (d > tol || d < -tol)) { p = d > 0 ? "claude" : "codex"; why = "more points left per day to the target" }
      else {
        if (fc["claude"] != "" && fc["codex"] != "" && fc["claude"] != fc["codex"]) { p = fc["claude"] < fc["codex"] ? "claude" : "codex"; why = "lower forecast" }
        else { p = used["claude"] <= used["codex"] ? "claude" : "codex"; why = "lower used percent" }
        why = ((ppd["claude"] > 0 || ppd["codex"] > 0) ? "equal points left per day; " : "both at or over the target; ") why
      }
    }
    # a side ranked first only by its lapsing credit (at or over the target) has no room until the owner redeems it: the
    # unit, required or optional, goes to the other side when that one has room; the reason names the credit to redeem
    if (cr[p] > 0 && used[p] >= target) {
      q = (p == "claude" ? "codex" : "claude")
      if (hasroom(q)) why = label(p) " ranks first only by a lapsing reset credit and has no room until it is redeemed, so " label(q) " has room; redeem the " label(p) " credit to use it"
      else why = why "; " label(p) " is over the target until its lapsing reset credit is redeemed; redeem the " label(p) " credit to use it"
      if (hasroom(q)) p = q
    }
    room = hasroom(p)
    printf "%s|%d|%s|%s|%s\n", p, room, why, txt["claude"], txt["codex"]
  }' <<<"$c
$x${credits:+
$credits}"
}

if [ "$MODE" = pick ]; then
  # One line: claude|codex <reason>, or "- <reason>" only when neither side has a fresh weekly reading.
  read_rows; IFS='|' read -r side _ why ct xt < <(pick_line) || true
  printf '%s %s (%s; %s)\n' "${side:--}" "${why:-no reading}" "${ct:-Claude: no reading}" "${xt:-Codex: no reading}"
  exit 0
fi

if [ "$MODE" = balance ]; then
  # The pick, worded for optional work. Equal-cost preference only; callers still check task cost and reserve in each window.
  read_rows; IFS='|' read -r side room why _ < <(pick_line) || true
  case "$side" in claude|codex) ;; *) echo '-|'; exit 0 ;; esac
  LC_ALL=C awk -F'|' -v target="$TARGET" -v pref="$side" -v room="$room" -v why="$why" '
  function num(v) { return v ~ /^[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$/ }
  function describe(label, text) {
    if (!num($2)) return label ": no reading"
    text = sprintf("%s %s%% used", label, $2)
    if ($13 == "fresh" && num($9) && num($10) && num($11))
      text = text sprintf("; %.2f points to %s%%, %.2f days left, %.2f points/day before reserve", $9, target, $10, $11)
    else text = text " [budget unavailable]"
    if (num($4)) text = text sprintf("; forecast ~%s%% [%s; advisory only]", $4, $12)
    return text
  }
  $1 == "claude" { ct = describe("Claude") }
  $1 == "codex" { xt = describe("Codex") }
  END {
    who = (pref == "codex" ? "Codex" : "the Claude subagents")
    # after a hand-off from a credit side, keep the hint: the credit lapses unless the owner redeems it
    hint = ""; if (index(why, "redeem the ") > 0) { hint = substr(why, index(why, "redeem the ")); hint = " R" substr(hint, 2) "." }
    if (room == 1) printf "%s|usage balance: %s; %s. Lean optional work (digests, exploration, second opinions) on %s for equal task costs; check cost and reserve in each window. The review floor does not move.%s\n", pref, ct, xt, who, hint
    else printf "%s|usage balance: %s; %s. The picked subscription has no room for optional work by this measure: defer it until a reset; a unit that must run goes to %s (%s). The review floor does not move.\n", pref, ct, xt, who, why
  }' <<<"$c
$x"
  exit 0
fi

# The retained Claude history, one row per line. At a week change a session can write an old weekly percent under the new
# reset time. A weekly reading of 5 percent or more from the first 10 minutes of its window (reset minus 7 days; 180 s of
# slack before it, reset times jitter) does not count: real use climbs far slower, and it is cumulative, so the next
# reading contains it. `early` is that rule, on one row.
EARLY_JQ='def early: try (.sd.p >= 5 and (.t - (.sd.r | if . > 100000000000 then . / 1000 else . end) + 604800 | . >= -180 and . <= 600)) catch false;'
claude_rows() {
  tail -n 5000 "$FILE" 2>/dev/null | jq -cR 'fromjson? | select(type == "object") | '"$EARLY_JQ"' if early then .sd = null else . end' 2>/dev/null
}

if [ "$MODE" = redeemed ]; then
  at="${2:-$NOW}"
  case "$at" in ''|*[!0-9]*) echo "usage-route.sh redeemed: the time must be epoch seconds" >&2; exit 2 ;; esac
  if [ "$at" -gt "$((NOW + 300))" ]; then echo "usage-route.sh redeemed: that time is in the future" >&2; exit 2; fi
  if [ "$at" -lt "$((NOW - 604800))" ]; then echo "usage-route.sh redeemed: the time must lie within the last 7 days" >&2; exit 2; fi
  at=$((10#$at))
  # Each session's last reading before the mark (st, Claude rows carry a session id; Codex rows are its own answers and
  # need none) and the peak since an earlier mark (pk, for the message and the record), from the history.
  pk=""; st="{}"
  if command -v jq >/dev/null 2>&1; then
    if [ "$PROVIDER" = codex ]; then HROWS=$(codex_row 2>/dev/null | jq -c '.[]' 2>/dev/null)
    elif [ -f "$FILE" ] && [ -r "$FILE" ]; then HROWS=$(tail -n 5000 "$FILE" 2>/dev/null)   # raw: st keeps every old value
    else HROWS=""; fi
    prevt=$( { [ -f "$MARKS_FILE" ] && tail -n 2000 "$MARKS_FILE" 2>/dev/null; } | jq -cR 'fromjson? | .t? | numbers' 2>/dev/null | jq -s --argjson at "$at" '[.[] | select(. < $at)] | max // 0' 2>/dev/null) || prevt=0
    case "$prevt" in ''|*[!0-9]*) prevt=0 ;; esac
    rec=$(printf '%s\n' "$HROWS" | jq -cR 'fromjson? | select(type == "object") | select((.t | type) == "number" and (.sd.p? | type) == "number" and (.sd.r? | type) == "number")' 2>/dev/null \
      | jq -cs --argjson at "$at" --argjson prev "$prevt" --arg prov "$PROVIDER" "$EARLY_JQ"'def sec: if . > 100000000000 then . / 1000 else . end;
          ([.[] | .sd.r | sec | select(. > $at)] | min // 0) as $r   # the window the mark falls in: the nearest reset after it (an idle session logging an old window is not it)
          | [.[] | select(.t == $at and ((.sd.r | sec) - $r | fabs) <= 180)] as $same
          | [.[] | select(.t < $at and ((.sd.r | sec) - $r | fabs) <= 180)] | sort_by(.t) as $pre
          | {pk: ([$pre[] | select(.t >= $prev and ($prov != "claude" or (early | not))) | .sd.p] | max),
             # a session whose only readings fall in the same second as the mark is known by the highest of them (a mark
             # written at the time of a reading must not miss a session that showed the old level in that same second)
             st: (([$same[] | select((.sid | type) == "string" and .sid != "")] | group_by(.sid) | map({key: .[0].sid, value: (map(.sd.p) | max)}) | from_entries)
                  + ([$pre[] | select((.sid | type) == "string" and .sid != "")] | group_by(.sid) | map({key: .[0].sid, value: (last | .sd.p)}) | from_entries))}' 2>/dev/null) || rec=""
    if [ -n "$rec" ]; then
      pk=$(printf '%s' "$rec" | jq -r '.pk // empty' 2>/dev/null); st=$(printf '%s' "$rec" | jq -c '.st' 2>/dev/null) || st="{}"
    fi
    case "$pk" in ''|*[!0-9.]*) pk="" ;; esac
    [ -n "$st" ] || st="{}"
  fi
  mkdir -p "$(dirname "$MARKS_FILE")" && printf '{"t":%s%s,"st":%s}\n' "$at" "${pk:+,\"pk\":$pk}" "$st" >> "$MARKS_FILE" || { echo "usage-route.sh redeemed: cannot write $MARKS_FILE" >&2; exit 1; }
  echo "$PROVIDER redemption recorded at $(date -r "$at" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$at" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$at")${pk:+, peak before it $pk%}"
  exit 0
fi
ROW=""; HISTORY="[]"
# All displays and decisions share the retained history: idle heartbeats must not
# evict the selected window's accepted peak from a shorter routing tail.
if [ "$PROVIDER" = codex ]; then
  # Sprint: was this read served from the (2-minute) cache? Only then is a fresh re-read past the cache worth a second scan.
  CODEX_CACHED=0
  if [ "$MODE" = sprint ] && [ -z "${MEGAVIBE_NOW:-}" ]; then
    _cc="$MV/usage/codex-row-forecast.cache"
    if [ -f "$_cc" ] && [ ! -L "$_cc" ]; then
      _at=$(head -n 1 "$_cc" 2>/dev/null)
      case "$_at" in ''|*[!0-9]*) ;; *) [ "$((NOW - _at))" -ge 0 ] && [ "$((NOW - _at))" -lt 120 ] && CODEX_CACHED=1 ;; esac
    fi
  fi
  ROW=$(codex_row); HISTORY="${ROW:-[]}"
elif [ -f "$FILE" ] && [ -r "$FILE" ]; then
  # Bound the input before parsing it once. The decision engine reduces each
  # selected window to its accepted peak; forecast and pace use this same snapshot.
  HISTORY=$(claude_rows | jq -sc '.' 2>/dev/null) || none
  [ -n "$HISTORY" ] || none
  ROW=$(jq -c 'select(length > 0)' <<<"$HISTORY" 2>/dev/null) || none
fi
PREV=$( [ -f "$STATE" ] && cat "$STATE" 2>/dev/null | jq -sc 'map(select(type == "object")) | last // empty' 2>/dev/null)
[ -n "$ROW" ] || { { [ "$MODE" = advisory ] && exit 0; [ "$MODE" = band ] && { echo normal; exit 0; }; none; }; }
[ -n "$PREV" ] || PREV='{}'

# shellcheck disable=SC2016
DECISION=$(jq -c --argjson now "$NOW" --argjson stale "$STALE" --argjson prev "$PREV" --argjson marks "$MARKS" '
  def sec: if . > 100000000000 then . / 1000 else . end;      # a resets_at in milliseconds
  # A window is live while its resets_at is ahead. Rows from idle sessions can be logged late
  # and carry an old window, so liveness (not append order) picks the window: the newest live
  # row names it, and usage only grows inside a window, so the highest reading of it is current.
  # The highest reading of a live window is also kept in the state file, keyed by its reset
  # time in seconds, so a peak outside the retained history, or a seconds/ms
  # mismatch, cannot hide it. With no live row at all the remembered reading stands
  # alone and counts as stale (no basis for `under`).
  def pick($k):
    [.[] | select(((.[$k].r? // null) | type) == "number" and ((.[$k].p? // null) | type) == "number" and .[$k].p >= 0 and ((.t? // 0) | type) == "number" and (.t? // 0) <= $now + 300 and ((.[$k].r | sec) > $now))] as $live   # a row without a numeric, non-negative reading, or dated in the future, is not evidence
    | (($prev.mx[$k]? // null) | if type == "object" and (.r | type) == "number" and (.p | type) == "number" and .r > $now then . else null end) as $alone
    | if ($live | length) == 0 then (if $alone == null then null else {p: $alone.p, r: $alone.r, t: 0} + (if $alone.mk != null then {mk: $alone.mk, fl: ($alone.fl // {})} else {} end) end)
      else ($live | last) as $l | ($l[$k].r | sec) as $rn
        | [$live[] | select((.[$k].r | sec) == $rn)] as $wr
        | ($prev.mx[$k]? // null) as $m
        # the latest redemption mark inside this weekly window (none: unchanged behaviour)
        | (if $k == "sd" then ([$marks[] | .t | select(. > $rn - 604800 and . <= $rn and . <= $now)] | max) else null end) as $mk
        | if $mk == null then
            # One reduction for the peak and freshness, irrespective of heartbeat count.
            ($wr | reduce .[] as $x ({p: null, t: 0};
              .p = ([.p, $x[$k].p] | max) | .t = ([.t, $x.t // 0] | max))) as $peak
            | $peak + {p: (if ($m | type) == "object" and $m.r == $rn and ($m.p | type) == "number" then ([$peak.p, $m.p] | max) else $peak.p end), r: $rn}
          else
            # After a mark the use is the highest reading since it, from readings of sessions that have refreshed since it: a
            # session seen before the mark counts again from its first reading below its last value before the mark, or its
            # first changed reading more than 15 minutes after it (no answer from before the credit is still in flight); a
            # session that merely repeats its old value never counts, however late. Sessions that have refreshed are kept in
            # the state, so a later climb back past the old value counts even after their fall left the rows read here.
            ($wr | map(select((.t | type) == "number")) | sort_by(.t)) as $wr
            | (($m | type) == "object" and $m.r == $rn and ($m.p | type) == "number" and $m.mk == $mk) as $mr
            | ([$marks[] | select(.t == $mk) | .st] | first // {}) as $st
            # when each session refreshed: only its readings from that moment on count, so an earlier answer in flight stays out
            | (if $mr and ($m.fl | type) == "object" then ($m.fl | with_entries(select((.value | type) == "number"))) else {} end) as $fl0
            # Reduce accepted rows once; do not build a growing array per heartbeat.
            | (reduce ($wr[] | select(.t >= $mk)) as $x ({fl: $fl0, p: null, t: 0};
                (($x.sid // "") as $s | ($st)[$s] // null) as $v
                | if $v == null or (.fl[($x.sid // "")] != null and $x.t >= .fl[($x.sid // "")]) or $x[$k].p < $v or ($x.t > $mk + 900 and $x[$k].p != $v)
                  then .fl[($x.sid // "")] = (.fl[($x.sid // "")] // $x.t)
                    | .p = ([.p, $x[$k].p] | max) | .t = ([.t, $x.t] | max)
                  else . end)) as $o
            # An old state with an empty refresh map can contain the former
            # synthetic zero. A mark alone never establishes a usage reading.
            | {p: ([$o.p] + (if $mr and ($fl0 | length) > 0 then [$m.p] else [] end) | max),
               r: $rn, t: $o.t, mk: $mk, fl: $o.fl}
          end end;
  def win($w; $len):
    if ($w | type) != "object" or ($w.p | type) != "number" or ($w.r | type) != "number" then null
    else (($w.r | sec) - $now) as $rem
      | ((1 - $rem / $len) | if . < 0 then 0 elif . > 1 then 1 else . end) as $el
      | {r: ($w.r | sec), used: $w.p, rem: $rem, el: $el, proj: (if $el >= 0.25 then $w.p / $el else null end),
         stale: (($now - ($w.t | tonumber? // 0)) > $stale)}      # old reading in a live window: still a floor for `over`, no basis for `under`
      + (if $w.mk != null then {mk: $w.mk, fl: $w.fl} else {} end)
    end;
  def human($s): if $s >= 172800 then "\($s / 86400 | floor)d"
                 elif $s >= 3600 then "\($s / 3600 | floor)h" else "\([$s / 60 | floor, 1] | max)m" end;
  win(pick("fh"); 18000) as $fh | win(pick("sd"); 604800) as $sd
  | (if ($prev.band | type) == "string" then $prev.band else "normal" end) as $cur
  | (($prev.since | numbers) // 0) as $since | (($prev.calm | numbers) // 0) as $calm   # a damaged state file is read as "no state"
  | ((($prev.pend | numbers) // 0) | if ($now - .) > 7200 then 0 else . end) as $pend    # a pending `under` evaluation lapses after 2h
  # Early week (no projection before 25% elapsed): a straight-line pace is the yardstick. 64% used
  # at day 1.2 (a pace of ~380%) read as normal until 2026-10-27; now 30 points ahead of the line
  # enters `over`, and an early `over` at 22.5% or more is not released before 25%: the projection
  # decides then (a release line rising with time would hand over to a stricter projection and
  # flap). Below 22.5% the projection at 25% would be under 90 anyway, so a 5-hour `over`, a new
  # week or an inherited `over` still leaves after the usual 30 minutes.
  | (($sd != null and ($sd.used >= 90 or ($sd.proj != null and $sd.proj > 100) or ($sd.el < 0.25 and $sd.used > 100 * $sd.el + 30)))
     or ($fh != null and $fh.used >= 85)) as $over_in
  | (($sd == null or ($sd.used < 85 and ($sd.proj == null or $sd.proj < 90) and ($sd.el >= 0.25 or $sd.used < 22.5)))
     and ($fh == null or $fh.used < 70)) as $over_out
  | ($sd != null and ($sd.used >= 75 or ($sd.proj != null and $sd.proj > 85)
                      or ($sd.el < 0.25 and $sd.used > 100 * $sd.el + 15))) as $under_out   # early week: no projection yet, so compare with a straight-line pace
  | (($sd != null and ($sd.stale | not) and (($sd.proj != null and $sd.proj < 70) or ($sd.rem <= 129600 and $sd.used < 60)))
     or ($fh != null and ($fh.stale | not) and $fh.rem <= 3600 and $fh.used < 50)) as $under_cand
  | ($under_cand and ($under_out | not)) as $under_in
  # c = when `over` first qualified to leave (readings below the leave thresholds); it resets whenever they stop qualifying
  | (if ($fh == null and $sd == null) then {b: "normal", s: ($since | if $cur == "normal" then . else $now end), p: 0, c: 0}        # no live window: no evidence at all
     elif $over_in then {b: "over", s: $now, p: 0, c: 0}
     elif $cur == "over" and ($over_out | not) then {b: "over", s: $since, p: 0, c: 0}
     elif $cur == "over" and ($calm == 0 or ($now - $calm) < 1800) then {b: "over", s: $since, p: 0, c: (if $calm == 0 then $now else $calm end)}
     elif $under_in then
       (if $cur == "under" then {b: "under", s: $since, p: 0, c: 0}
        elif $pend > 0 and ($now - $pend) >= 1800 then {b: "under", s: $now, p: 0, c: 0}
        else {b: "normal", s: ($since | if $cur == "normal" then . else $now end), p: (if $pend > 0 then $pend else $now end), c: 0} end)
     else {b: "normal", s: ($since | if $cur == "normal" then . else $now end), p: 0, c: 0} end) as $n
  | (if $n.b == "over" then (if $fh != null and $fh.used >= 85 then "5h" else "7d" end)
     elif ($sd != null and $sd.rem <= 129600 and $sd.used < 60) or ($sd != null and $sd.proj != null and $sd.proj < 70) then "7d" else "5h" end) as $which
  | (if $which == "5h" then $fh else $sd end) as $w0
  | (if $w0 != null then [$which, $w0] elif $which == "5h" then ["7d", $sd] else ["5h", $fh] end) as $pair   # a held band may have lost its own window to a reset
  | {band: $n.b, since: $n.s, pend: $n.p, calm: $n.c,
     mx: {fh: ($fh | if . == null then null else {r: .r, p: .used} end), sd: ($sd | if . == null then null else {r: .r, p: .used} + (if .mk != null then {mk, fl} else {} end) end)},
     wk: ($sd | if . == null then null else {used, proj, rem, stale} end),
     five_hour: ($fh | if . == null then null else {used, stale} end),
     reason: (if $pair[1] == null then "" else "\($pair[0]) \($pair[1].used | floor)% used, resets in \(human($pair[1].rem))" end)}
' <<<"$ROW" 2>/dev/null) || none
[ -n "$DECISION" ] || { { [ "$MODE" = advisory ] && exit 0; [ "$MODE" = band ] && { echo normal; exit 0; }; none; }; }

BAND=$(jq -r '.band' <<<"$DECISION" 2>/dev/null) || none
[ -n "$BAND" ] || none
REASON=$(jq -r '.reason' <<<"$DECISION" 2>/dev/null) || none
NEWSTATE=$(jq -c '{band, since, pend, calm, mx}' <<<"$DECISION")
# keep the history bounded: past 2 MB, keep the newest 5000 rows
if [ "$PEEK" = 0 ] && [ -f "$FILE" ] && [ "$(wc -c < "$FILE" 2>/dev/null | tr -d ' ')" -gt 2097152 ] 2>/dev/null; then
  tail -n 5000 "$FILE" > "$FILE.$$" 2>/dev/null && mv -f "$FILE.$$" "$FILE" 2>/dev/null || rm -f "$FILE.$$" 2>/dev/null
fi
if [ "$PEEK" = 0 ] && { [ ! -e "$STATE" ] || [ -f "$STATE" ]; } && [ "$NEWSTATE" != "$(jq -c '{band: (.band // "normal"), since: (.since // 0), pend: (.pend // 0), calm: (.calm // 0), mx: {fh: (.mx.fh? // null), sd: (.mx.sd? // null)}}' <<<"$PREV" 2>/dev/null)" ]; then
  if mkdir -p "$(dirname "$STATE")" 2>/dev/null && printf '%s\n' "$NEWSTATE" > "$STATE.$$" 2>/dev/null; then
    mv -f "$STATE.$$" "$STATE" 2>/dev/null || rm -f "$STATE.$$" 2>/dev/null
  fi
fi

if [ "$MODE" = forecast ]; then
  FC=$(emit_forecast) || FC=""; [ -n "$FC" ] || FC="|||||||||unavailable|unavailable||missing"
  printf '%s|%s|%s\n' "$PROVIDER" "$(jq -r '(.wk.used // "")' <<<"$DECISION")" "$FC"
  [ "$CREDIT_DISPLAY" = 0 ] || credit_forecast_text
  exit 0
fi
if [ "$MODE" = sprint ]; then
  IFS='|' read -r s_used s_rem s_fh s_flr < <(jq -r '[(.wk.used // ""), (.wk.rem // ""), (.mx.fh.p // ""), (.mx.fh.r // "")] | map(tostring) | join("|")' <<<"$DECISION" 2>/dev/null) || true
  s_in=$(LC_ALL=C awk -v r="${s_rem:-}" -v h="$SHOURS" 'BEGIN { if (r !~ /^[0-9]+([.][0-9]+)?$/ || r + 0 <= 0) print "none"; else if (r + 0 < 600) print "out"; else if (r + 0 <= h * 3600) print "in"; else print "out" }')
  s_hl=""; [ "$s_in" = none ] || s_hl=$(LC_ALL=C awk -v r="$s_rem" 'BEGIN { printf "%.1f", r / 3600 }')
  if [ "${MEGAVIBE_SPRINT:-1}" = 0 ]; then printf '%s|-|%s|%s|||||off|\n' "$PROVIDER" "$s_hl" "${s_used:-}"; exit 0; fi
  if [ "$s_in" != in ]; then printf '%s|-|%s|%s|||||outside|\n' "$PROVIDER" "$s_hl" "${s_used:-}"; exit 0; fi
  # inside the window a cached Codex reading is not good enough: run once more past the cache
  if [ "$PROVIDER" = codex ] && [ "$SPRINT_FRESH" != 1 ] && [ -z "${MEGAVIBE_NOW:-}" ] && [ "${CODEX_CACHED:-0}" = 1 ]; then
    fresh=$(_MEGAVIBE_SPRINT_FRESH=1 MEGAVIBE_ROUTER_PROVIDER=codex bash "$0" sprint 2>/dev/null)
    case "$fresh" in codex\|*) printf '%s\n' "$fresh"; exit 0 ;; esac   # a re-run that printed nothing falls through to this pass
  fi
  OT=$TARGET; TARGET=$STARGET; SPRINT_BURST=1; FSTALE=2100; [ "$STALE" -ge 2100 ] || FSTALE=$STALE
  FC=$(emit_forecast) || FC=""
  IFS='|' read -r _ s_fc s_spare s_spend s_basis _ <<<"${FC:-|||||}"
  # The five-hour window climbing fast: its rise (the highest rate over every pair of a recent and an earlier reading, at least a minute of span, five for a one-point tick), continued for a
  # 30-minute unit, is added to its used percent before the 85 check.
  case "$s_flr" in ''|*[!0-9.]*) s_flr=null ;; esac
  s_fhadd=$(jq -r --argjson now "$NOW" --argjson lr "${s_flr:-null}" 'def sec: if . > 100000000000 then . / 1000 else . end;
      [.[] | select(type == "object" and (.fh.p | type) == "number" and (.t | type) == "number" and .t <= $now)] | sort_by(.t)
      | map(select(($lr | type) == "number" and (.fh.r | type) == "number" and (((.fh.r | sec) - $lr) | fabs) <= 180)) as $rows
      # EVERY recent endpoint pair counts (no single anchor an equal repeat or a one-point follow-up could move away from the evidence):
      # each row of the last hour is a possible high, paired with every earlier row within 30 minutes of it, or with the row just before it
      # whatever its age up to two hours (sparse sampling, e.g. a probe every 30 minutes). Each pair rates its rise over the real interval
      # (at least a minute, five for a one-point tick) and continues it through the age of the high plus a 30-minute unit; the highest wins.
      | ([range(0; $rows | length) as $hi | $rows[$hi] as $H | select($H.t >= $now - 3600)
          | range(0; $hi) as $lo | $rows[$lo] as $L
          | select(($H.t - $L.t) <= 1800 or ($lo == $hi - 1 and ($H.t - $L.t) <= 7200))
          | select(($H.fh.p - $L.fh.p) > 0)
          # whole-percent readings: a rise of 2 points or more is rated one point higher (like the weekly burst); a single one-point
          # tick is noise and rated as it reads
          | (if ($H.fh.p - $L.fh.p) >= 2 then (($H.fh.p - $L.fh.p + 1) / ([($H.t - $L.t), 60] | max)) else (($H.fh.p - $L.fh.p) / ([($H.t - $L.t), 300] | max)) end)
          | . * (1800 + ([($now - $H.t), 0] | max))] | max) // 0' <<<"$HISTORY" 2>/dev/null)
  case "$s_fhadd" in ''|*[!0-9.]*) s_fhadd=0 ;; esac
  s_reason=$(LC_ALL=C awk -v fc="$s_fc" -v spare="$s_spare" -v used="${s_used:-}" -v fh="${s_fh:-}" -v fhadd="$s_fhadd" -v t="$STARGET" -v ot="$OT" 'BEGIN {
    if (fc !~ /^[0-9]+([.][0-9]+)?$/) print "no-forecast"
    else if (fh ~ /^[0-9]+([.][0-9]+)?$/ && ((fh + fhadd) * 10 > 849 + 0.0000001)) print "5h-hot"
    else if (spare + 0 < 2 || used + 0 > t - 2 || ot + 0 >= t + 0) print "no-room"
    else print "ok" }')
  s_state="-"; [ "$s_reason" != ok ] || s_state=sprint
  s_fhp=$(LC_ALL=C awk -v fh="${s_fh:-}" -v add="$s_fhadd" 'BEGIN { if (fh !~ /^[0-9]+([.][0-9]+)?$/) exit; x = (fh + add) * 10; c = (x == int(x)) ? x : int(x) + 1; print c / 10 }')
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$PROVIDER" "$s_state" "$s_hl" "${s_used:-}" "$s_fc" "$s_spare" "$s_spend" "$s_basis" "$s_reason" "${s_fhp:-}"
  exit 0
fi
if [ "$MODE" = pace ]; then
  PACE=$(emit_pace) || none
  [ -n "$PACE" ] || none
  printf '%s\n' "$PACE"
  exit 0
fi
if [ "$MODE" = status ] || [ "$MODE" = status-pace ]; then
  STATUS=$(jq -r --arg b "$BAND" --arg r "$REASON" '[$b, (.wk.used // "" | if type == "number" then floor else . end), (.wk.proj // "" | if type == "number" then floor else . end), (.wk.rem // "" | if type == "number" then floor else . end), (.wk.stale // false | if . then 1 else 0 end), $r] | map(tostring) | join("|")' <<<"$DECISION" 2>/dev/null) || none
  # Never append pace to a missing status prefix: it would shift every column.
  [ -n "$STATUS" ] || none
  if [ "$MODE" = status-pace ]; then
    PACE=$(emit_pace) || PACE=""
    [ -n "$PACE" ] || PACE="$PROVIDER||||||"
    printf '%s|%s\n' "$STATUS" "$PACE"
  else printf '%s\n' "$STATUS"; fi
  exit 0
fi
if [ "$MODE" = codex-band ]; then printf '%s\n' "$BAND"; exit 0; fi
if [ "$MODE" = codex ]; then
  # Advice only: the band and its reason. The effort field stays empty since 2026-10-11 (the automatic
  # xhigh for reviews was removed: no better in a blind benchmark, and it timed out on real large reviews);
  # the field is kept so callers that read four fields keep working.
  EFF=""
  printf '%s||%s|%s\n' "$BAND" "$EFF" "$REASON"
  exit 0
fi
if [ "$MODE" = band ]; then printf '%s\n' "$BAND"; exit 0; fi

if [ "$MODE" = advisory ]; then
  [ -n "$REASON" ] || exit 0
  case "$BAND" in
    over)  printf 'usage router: Claude %s. Pass model:"haiku" (digest, extract) or model:"sonnet" to every subagent and never let one inherit the session model; the reviewer subagent stays as pinned.\n' "$REASON" ;;
    under) printf 'usage router: Claude %s. Capacity left unused at reset is lost: let judgment-heavy subagents inherit the session model instead of pinning Sonnet.\n' "$REASON" ;;
  esac
  exit 0
fi

rank_model() { case "$1" in *haiku*) echo 1;; *sonnet*) echo 2;; *opus*) echo 3;; *fable*) echo 4;; *) echo 0;; esac; }
rank_effort() { case "$1" in low) echo 1;; medium) echo 2;; high) echo 3;; xhigh) echo 4;; max) echo 5;; *) echo 0;; esac; }
CUR_M=$(jq -r '.model // empty' "$SETTINGS" 2>/dev/null); CUR_E=$(jq -r '.effortLevel // empty' "$SETTINGS" 2>/dev/null)
RM=$(rank_model "$CUR_M"); RE=$(rank_effort "$CUR_E"); MODEL=""; EFFORT=""
case "$BAND" in
  over)  { [ "$RM" -eq 0 ] || [ "$RM" -gt 2 ]; } && MODEL="sonnet"
         { [ "$RE" -eq 0 ] || [ "$RE" -gt 2 ]; } && EFFORT="medium" ;;
  under) [ "$RM" -ge 1 ] && [ "$RM" -lt "$(rank_model "$UP")" ] && MODEL="$UP" ;;
esac
printf '%s|%s|%s|%s\n' "$BAND" "$MODEL" "$EFFORT" "$REASON"
exit 0
