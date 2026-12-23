#!/bin/bash
# /bin/bash tests/usage-advisory.test.sh — fixtures only: temp project, stub usage-route.sh, temp MEGAVIBE_HOME.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOK="$REPO/template/.claude/hooks/usage-advisory.sh"
OLD_HOOK="${OLD_HOOK:-}"   # optional: a copy of the pre-change hook to compare against
T=$(mktemp -d "${TMPDIR:-/tmp}/usage-advisory.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
P="$T/proj"; mkdir -p "$P/.agent/LOGS" "$T/mv/scripts" "$T/home" "$T/tmpdir"
export TMPDIR="$T/tmpdir"
export HOME="$T/home" MEGAVIBE_HOME="$T/mv"
unset MEGAVIBE_ROUTER
cat > "$T/mv/scripts/usage-route.sh" <<'STUB'
#!/bin/bash
case "$1" in
  band) [ -n "${STUB_BAND_FAIL:-}" ] && exit 3; echo "${STUB_BAND:-normal}" ;;
  balance) echo "${STUB_BALANCE:--|}" ;;
  advisory) echo "${STUB_ADVISORY:-}" ;;
  sprint-advice)
    printf '%s' "${2:-}" > "${STUB_ARGLOG:-/dev/null}"
    [ -n "${STUB_SPRINT_SLEEP:-}" ] && { { sleep "$STUB_SPRINT_SLEEP" & }; sleep "$STUB_SPRINT_SLEEP"; }
    [ -n "${STUB_SPRINT:-}" ] && printf '%s\n' "$STUB_SPRINT"
    exit "${STUB_SPRINT_RC:-0}" ;;
  forecast) if [ "${MEGAVIBE_ROUTER_PROVIDER:-claude}" = codex ]; then echo "${STUB_FC_CODEX:-}"; else echo "${STUB_FC_CLAUDE:-}"; fi ;;
  pace)
    if [ -n "${STUB_SLEEP:-}" ]; then
      [ -n "${STUB_CHILD:-}" ] && { sleep "$STUB_SLEEP" & }   # a child that inherits stdout and outlives the stub
      sleep "$STUB_SLEEP"
    fi
    if [ "${MEGAVIBE_ROUTER_PROVIDER:-claude}" = codex ]; then echo "${STUB_PACE_CODEX:-codex||||||}"; else echo "${STUB_PACE_CLAUDE:-claude||||||}"; fi ;;
esac
STUB
FLAG="$P/.agent/LOGS/.usage-band.s1"
reset() { rm -f "$FLAG"; unset STUB_SLEEP STUB_CHILD STUB_SPRINT STUB_SPRINT_SLEEP STUB_SPRINT_RC STUB_FC_CLAUDE STUB_FC_CODEX STUB_BAND STUB_BALANCE STUB_ADVISORY STUB_BAND_FAIL; export STUB_PACE_CLAUDE='claude||||||' STUB_PACE_CODEX='codex||||||'; }
# pace line: provider|used|elapsed|linear|recent_rate|recent_proj|remaining
claude_pace() { export STUB_PACE_CLAUDE="claude|$1|$2|$3|$4|$5|3"; }
codex_pace() { export STUB_PACE_CODEX="codex|$1|$2|$3|$4|$5|3"; }
ev() { jq -nc --arg e "$1" '{hook_event_name:$e,session_id:"s1"}'; }
run() { (cd "$P" && bash "${H:-$HOOK}"); }
ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null; }

reset
export STUB_FC_CLAUDE='claude|4|0.222|37.3|57.7|0.61|elapsed-window|37.3|91|6.25|14.56|unreliable-early-window|fresh||missing'
o=$(ev SessionStart | run | ctx)
check 'actual budget leads and the early forecast is flagged' '[[ "$o" == *"claude 4% used; 91.00 points left, 6.25 days left, 14.56 points/day before reserve; forecast ~37.3% [unreliable-early-window; advisory only]"* ]]'
export STUB_FC_CLAUDE='claude|4|0.167|28|67|0.63|elapsed-window|28|91|6|15.1666666667|estimate|fresh||missing'
o=$(ev PreToolUse | run | ctx)
check 'leaving first day refreshes even within the same used bucket' '[[ "$o" == *"forecast ~28% [estimate; advisory only]"* ]]'
o=$(ev PreToolUse | run | ctx)
check 'unchanged actual bucket and quality is quiet' '[ -z "$o" ]'

reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''
o=$(ev SessionStart | run | ctx)
check 'SessionStart, known: exact line with both basis words' '[[ "$o" == *"usage router: budgets claude 147 (linear), codex 222 (linear)"* ]]'

reset; claude_pace 50 40 147 90 120; codex_pace 60 30 222 '' ''
o=$(ev SessionStart | run | ctx)
check 'legacy router without budgets: linear headline and recent estimate' '[[ "$o" == *"claude 147 (linear; recent 120)"* ]] && [[ "$o" == *"codex 222 (linear)"* ]]'
reset; claude_pace 50 40 147 90 120; codex_pace 60 30 222 '' ''; export STUB_FC_CLAUDE='claude|50|0.6|109.4|-14.4|0.5|6h+24h'
o=$(ev SessionStart | run | ctx)
check 'legacy router without budgets: forecast and linear display compatibility' '[[ "$o" == *"claude 109 (forecast; linear 147)"* ]] && [[ "$o" == *"codex 222 (linear)"* ]]'
reset; claude_pace 50 40 '' 90 120; codex_pace 60 30 222 '' ''
o=$(ev SessionStart | run | ctx)
check 'recent alone still shows' '[[ "$o" == *"claude 50 (used; recent 120)"* ]]'
reset; claude_pace 50 40 147.9 '' ''; codex_pace 60 30 222 '' ''
o=$(ev SessionStart | run | ctx)
check 'truncated like the balance sentence (147.9 -> 147)' '[[ "$o" == *"claude 147 (linear)"* ]]'
reset; claude_pace 50 40 '' '' ''; codex_pace 61 30 '' '' ''
o=$(ev SessionStart | run | ctx)
check 'used when no projection' '[[ "$o" == *"claude 50 (used)"* ]] && [[ "$o" == *"codex 61 (used)"* ]]'
reset; claude_pace 50 40 147 '' ''
o=$(ev SessionStart | run | ctx)
check 'one unknown: speaks, other says unknown' '[[ "$o" == *"claude 147 (linear), codex unknown"* ]]'
reset
o=$(ev SessionStart | run)
check 'both unknown, normal band: silent' '[ -z "$o" ]'

reset; export STUB_BAND=under STUB_ADVISORY='upgrade.'
o=$(ev SessionStart | run | ctx)
check 'advisory band, projections unknown: advisory and a line with unknown' '[[ "$o" == "upgrade. usage router: budgets claude unknown, codex unknown" ]] || [[ "$o" == *"upgrade."* && "$o" == *"budgets claude unknown, codex unknown"* ]]'

reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''
ev PreToolUse | run | ctx >/dev/null
o=$(ev PreToolUse | run)
check 'Agent path: identical state is silent' '[ -z "$o" ]'
reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''
o=$(ev PreToolUse | run | ctx)
check 'Agent path: first call speaks' '[[ "$o" == *"claude 147 (linear), codex 222 (linear)"* ]]'
codex_pace 60 30 228 '' ''
o=$(ev PreToolUse | run)
check 'move inside the same 10-point bucket: silent' '[ -z "$o" ]'
codex_pace 60 30 131 '' ''
o=$(ev PreToolUse | run)
check 'every projection at 100 or more is one bucket: silent' '[ -z "$o" ]'
codex_pace 60 30 95 '' ''
o=$(ev PreToolUse | run | ctx)
check 'move to another bucket: speaks again' '[[ "$o" == *"codex 95 (linear)"* ]]'
printf 'normal:-' > "$FLAG"
o=$(ev PreToolUse | run | ctx)
check 'legacy two-field flag: speaks' '[[ "$o" == *"budgets claude 147"* ]]'
printf 'normal' > "$FLAG"
o=$(ev PreToolUse | run | ctx)
check 'legacy bare-band flag: speaks' '[[ "$o" == *"budgets claude 147"* ]]'

reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''; export STUB_BAND_FAIL=1
o=$(ev SessionStart | run)
check 'failed band call: no projections line (as before: silent)' '[ -z "$o" ]'
unset STUB_BAND_FAIL

# bounded pace calls
reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''; export STUB_SLEEP=30
s=$SECONDS; o=$(ev SessionStart | run); e=$((SECONDS - s))
check "slow pace stub: finishes in under 8 s ($e s), unknown" '[ "$e" -lt 8 ] && [ -z "$o" ]'
reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''; export STUB_SLEEP=30 STUB_CHILD=1
s=$SECONDS; o=$(ev SessionStart | run); e=$((SECONDS - s))
check "slow stub with background child holding stdout: under 8 s ($e s)" '[ "$e" -lt 8 ] && [ -z "$o" ]'
echo "worst-case hook time: ${e}s"
reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''
mkdir -p "$T/nobin"; for c in bash jq cat cut mkdir rm mktemp tr awk sed head printf; do p=$(command -v "$c") && [ -x "$p" ] && ln -sf "$p" "$T/nobin/$c"; done
o=$(ev SessionStart | (cd "$P" && PATH="$T/nobin" /bin/bash "$HOOK"); echo "rc=$?")
check 'no perl on PATH: exit 0, unknown, silent' '[ "$o" = "rc=0" ]'
check 'no temp files left behind' '[ -z "$(ls "$TMPDIR" | grep usage-pace)" ]'

# a bucket move under an unchanged band and preference re-sends only the projections line
reset; export STUB_BAND=under STUB_ADVISORY='upgrade advice.' STUB_BALANCE='claude|lean on claude.'; claude_pace 50 40 75 '' ''; codex_pace 60 30 222 '' ''
ev PreToolUse | run | ctx >/dev/null
claude_pace 50 40 69 '' ''
o=$(ev PreToolUse | run | ctx)
check 'bucket move, same band and preference: projections line only' '[ "$o" = "usage router: budgets claude 69 (linear), codex 222 (linear)" ]'
# existing behaviour unchanged when projections are unknown (needs the old hook)
if [ -n "$OLD_HOOK" ] && [ -f "$OLD_HOOK" ]; then
  for case_ in "over|-|over advice." "under|-|under advice." "normal|codex|" "normal|claude|"; do
    IFS='|' read -r b p a <<<"$case_"
    for evn in SessionStart PreToolUse; do
      reset; export STUB_BAND=$b STUB_ADVISORY="$a" STUB_BALANCE="$p|lean on $p."
      [ "$p" = "-" ] && export STUB_BALANCE='-|'
      n=$(ev $evn | H="$HOOK" run | ctx); rm -f "$FLAG"
      old=$(ev $evn | H="$OLD_HOOK" run | ctx)
      stripped="${n% usage router: budgets claude unknown, codex unknown}"
      stripped="${stripped#usage router: budgets claude unknown, codex unknown}"
      check "unchanged vs old hook: $b/$p/$evn" '[ "$stripped" = "$old" ]'
    done
  done
fi

# ---- end-of-window sprint advice (usage-route.sh sprint-advice) ---------------------------------------------------
SC='usage sprint: Claude weekly window resets in 2.5 h. Top model tier on the hardest open work; the 100% backstop and the review floor are unchanged.'
SX='usage sprint: Codex weekly window resets in 1.0 h. Top model tier on the hardest open work; the 100% backstop and the review floor are unchanged.'
reset; claude_pace 90 98 91 '' ''; codex_pace 60 30 75 '' ''
ev PreToolUse | run | ctx >/dev/null; k0=$(cat "$FLAG")
check 'no sprint: the flag keeps its four fields (nothing changes for a session that never sprints)' '[ "$k0" = "normal:-:9:7" ]'
export STUB_SPRINT="$SC"
o=$(ev PreToolUse | run | ctx)
check 'sprint starts mid-session: the advice is spoken, with the projections line' '[[ "$o" == *"$SC"* ]] && [[ "$o" == *"budgets claude 91"* ]]'
check 'sprint state is in the flag' '[ "$(cat "$FLAG")" = "normal:-:9:7:sc" ]'
o=$(ev PreToolUse | run)
check 'same sprint state: silent' '[ -z "$o" ]'
claude_pace 90 98 81 '' ''
o=$(ev PreToolUse | run | ctx)
check 'bucket move inside a sprint: projections line only' '[ "$o" = "usage router: budgets claude 81 (linear), codex 75 (linear)" ]'
o=$(ev SessionStart | run | ctx)
check 'SessionStart restates the sprint advice' '[[ "$o" == *"$SC"* ]]'
export STUB_SPRINT="$SC
$SX"
o=$(ev PreToolUse | run | ctx)
check 'second subscription joins: both sentences' '[[ "$o" == *"$SC"* ]] && [[ "$o" == *"$SX"* ]] && [ "$(cat "$FLAG")" = "normal:-:8:7:scx" ]'
export STUB_SPRINT="$SC"
o=$(ev PreToolUse | run | ctx)
check 'one of two leaves the sprint: withdrawn for that one by name, the other restated' '[[ "$o" == *"sprint advice for Codex no longer applies"* ]] && [[ "$o" != *"for Claude no longer"* ]] && [[ "$o" == *"$SC"* ]] && [ "$(cat "$FLAG")" = "normal:-:8:7:sc" ]'
export STUB_SPRINT_SLEEP=30
s=$SECONDS; o=$(ev PreToolUse | run | ctx); e=$((SECONDS - s))
check "sprint call times out mid-sprint: unknown, not over (no withdrawal, flag kept; $e s)" '[ "$e" -lt 10 ] && [[ "$o" != *"no longer applies"* ]] && [ "$(cat "$FLAG")" = "normal:-:8:7:sc" ]'
unset STUB_SPRINT_SLEEP; export STUB_SPRINT_RC=3
o=$(ev PreToolUse | run | ctx)
check 'sprint call fails mid-sprint: unknown too' '[[ "$o" != *"no longer applies"* ]] && [ "$(cat "$FLAG")" = "normal:-:8:7:sc" ]'
unset STUB_SPRINT_RC; export STUB_SPRINT="${SC%; the 100*}"
o=$(ev SessionStart | run | ctx)
check 'a cut-off sentence (no closing words) is not relayed' '[[ "$o" != *"usage sprint: Claude"* ]]'
export STUB_SPRINT="$SC"; ev PreToolUse | run >/dev/null
unset STUB_SPRINT
o=$(ev PreToolUse | run | ctx)
check 'sprint over (reset or target reached): withdrawn once, in words' '[[ "$o" == *"end-of-window sprint advice for Claude no longer applies"* ]] && [ "$(cat "$FLAG")" = "normal:-:8:7" ]'
o=$(ev PreToolUse | run)
check 'after the withdrawal: silent' '[ -z "$o" ]'
reset; export STUB_BAND=over STUB_ADVISORY='over advice.' STUB_SPRINT="$SC"; claude_pace 90 98 91 '' ''
o=$(ev SessionStart | run | ctx)
check 'over band and sprint together: sprint advice first, then the band sentence' '[[ "$o" == "$SC over advice."* ]]'
reset; export STUB_SPRINT='something else entirely'; claude_pace 90 98 91 '' ''
o=$(ev SessionStart | run | ctx)
check 'output that is not a sprint sentence is never relayed' '[[ "$o" != *"something else"* ]] && [ "$(cat "$FLAG")" = "normal:-:9:u" ]'
reset; export STUB_SPRINT="$SC" STUB_SPRINT_SLEEP=30; claude_pace 90 98 91 '' ''
s=$SECONDS; o=$(ev SessionStart | run | ctx); e=$((SECONDS - s))
check "slow sprint call with a child holding stdout: under 10 s ($e s), no sprint text" '[ "$e" -lt 10 ] && [[ "$o" != *"usage sprint"* ]]'
reset; export STUB_SPRINT="$SC" STUB_BAND_FAIL=1
o=$(ev SessionStart | run)
check 'failed band call: silent, sprint included' '[ -z "$o" ]'
unset STUB_BAND_FAIL
reset; claude_pace 90 98 91 '' ''; printf 'normal:-:9:u:sc' > "$FLAG"
o=$(ev PreToolUse | (cd "$P" && PATH="$T/nobin" /bin/bash "$HOOK") | ctx)
check 'no perl mid-sprint: the sprint state is unknown, not over (no withdrawal, flag kept)' '[[ "$o" != *"no longer applies"* ]] && [ "$(cat "$FLAG")" = "normal:-:u:u:sc" ]'
reset; claude_pace 90 98 91 '' ''; export STUB_SPRINT="${SC% the 100*} $(printf 'x%.0s' $(seq 1 1300)) the 100% backstop and the review floor are unchanged."
o=$(ev SessionStart | run | ctx)
check 'an overlong line is not relayed, in part or whole' '[[ "$o" != *"usage sprint"* ]]'
reset; claude_pace 50 40 147 '' ''; codex_pace 60 30 222 '' ''; export STUB_SLEEP=30 STUB_SPRINT_SLEEP=30 STUB_SPRINT="$SC"
s=$SECONDS; o=$(ev SessionStart | run); e=$((SECONDS - s))
check "slow pace calls AND a slow sprint call: still under the 10 s hook deadline ($e s)" '[ "$e" -lt 9 ]'
# the hook asks for sprint-advice with --peek: an older installed router has no such mode and would run its state-writing default
reset; export STUB_ARGLOG="$T/sprint-arg" STUB_SPRINT="$SC"; claude_pace 90 98 91 '' ''
ev PreToolUse | run >/dev/null
check 'the hook calls sprint-advice with --peek' '[ "$(cat "$T/sprint-arg" 2>/dev/null)" = "--peek" ]'
unset STUB_ARGLOG STUB_SPRINT
# a failed band lookup keeps the whole previous flag, so the sprint withdrawal after recovery is emitted exactly once
reset; claude_pace 90 98 91 '' ''; printf 'over:codex:9:6:sc' > "$FLAG"; export STUB_BAND_FAIL=1
ev PreToolUse | run >/dev/null
check 'a failed band call leaves the previous flag byte for byte (the sprint field stays in field five)' '[ "$(cat "$FLAG")" = "over:codex:9:6:sc" ]'
unset STUB_BAND_FAIL; export STUB_BAND=over STUB_BALANCE='codex|lean on codex.'
o=$(ev PreToolUse | run | ctx)
check 'after recovery with the sprint over: the withdrawal is emitted' '[[ "$o" == *"advice for Claude no longer applies"* ]]'
o=$(ev PreToolUse | run | ctx)
check 'and not a second time' '[[ "$o" != *"no longer applies"* ]]'
unset STUB_BAND STUB_BALANCE
# a failed band lookup for a session that never sprinted behaves exactly as before (balance advice is emitted, flag from the half-built key)
reset; printf 'over:claude:10:5' > "$FLAG"; export STUB_BAND_FAIL=1 STUB_BALANCE='codex|lean on codex.'
o=$(ev PreToolUse | run | ctx)
check 'failed band call, four-field previous flag, balance changes: the balance advice is still emitted and the flag is written as before' '[[ "$o" == *"lean on codex"* ]] && [ "$(cat "$FLAG")" = ":codex" ]'
unset STUB_BAND_FAIL STUB_BALANCE
# terminating the hook while the router runs leaves no temp file behind
reset; claude_pace 90 98 91 '' ''; export STUB_SPRINT_SLEEP=3 STUB_SPRINT="$SC"
TD=$(mktemp -d); ev SessionStart > "$TD/in.json"; ( cd "$P" && TMPDIR="$TD" exec bash "$HOOK" < "$TD/in.json" >/dev/null 2>&1 ) & HP=$!
sleep 1; kill -TERM "$HP" 2>/dev/null; wait "$HP"; HRC=$?; sleep 4
check 'a cancelled hook exits 0 (the hook never fails the session)' '[ "$HRC" = 0 ]'
check 'the hook terminated by SIGTERM while the router runs leaves no usage-sprint temp file' '[ -z "$(ls "$TD" 2>/dev/null | grep usage-sprint)" ]'
unset STUB_SPRINT_SLEEP STUB_SPRINT
# per-provider unknown: one provider's check failing does not hide the other one's change
reset; claude_pace 90 98 91 '' ''; printf 'normal:-:9:u:scx' > "$FLAG"
export STUB_SPRINT='usage sprint-unknown: Codex'
o=$(ev PreToolUse | run | ctx)
check 'Claude left the sprint while Codex is unknown: Claude withdrawn by name, Codex kept in the flag' '[[ "$o" == *"advice for Claude no longer applies"* ]] && [[ "$o" != *"Codex no longer"* ]] && [ "$(cat "$FLAG")" = "normal:-:9:u:sx" ]'
printf 'normal:-:9:u:sc' > "$FLAG"; export STUB_SPRINT="$SC
usage sprint-unknown: Codex"
o=$(ev PreToolUse | run | ctx)
check 'Claude still sprinting, Codex unknown and never announced: flag stays sc, no withdrawal' '[[ "$o" != *"no longer applies"* ]] && [ "$(cat "$FLAG")" = "normal:-:9:u:sc" ]'
unset STUB_SPRINT
# a failed band lookup checks nothing: the sprint state the session was told stands (no false withdrawal)
reset; export STUB_BAND_FAIL=1; printf 'over:-:9:u:sc' > "$FLAG"
o=$(ev PreToolUse | run | ctx)
check 'band call fails while a sprint is active: no sprint withdrawal' '[[ "$o" != *"sprint advice"* ]] && [[ "$(cat "$FLAG")" == *:sc ]]'
unset STUB_BAND_FAIL
check 'no temp files left behind (sprint)' '[ -z "$(ls "$TMPDIR" | grep usage-)" ]'

# Relay real router text through the stub so the hook deadline does not depend
# on fixture-generation time or machine load.
reset
REAL_ROUTER="$REPO/scripts/usage-route.sh"
export MEGAVIBE_NOW=2000000040 MEGAVIBE_USAGE_FILE="$T/usage.jsonl"
export MEGAVIBE_CODEX_HOME="$T/codex" MEGAVIBE_USER_SETTINGS="$T/settings.json"
mkdir -p "$MEGAVIBE_CODEX_HOME/sessions/fixture"
for sample in 90:9000 4:3600; do
  u=${sample%:*}; left=${sample#*:}
  printf '{"t":%s,"sid":"fixture","sd":{"p":%s,"r":%s}}\n' "$MEGAVIBE_NOW" "$u" "$((MEGAVIBE_NOW + left))" > "$MEGAVIBE_USAGE_FILE"
  jq -nc --argjson now "$MEGAVIBE_NOW" '{timestamp: ($now | todateiso8601), payload: {rate_limits: {primary: {window_minutes: 10080, used_percent: 90, resets_at: ($now + 302400)}}}}' > "$MEGAVIBE_CODEX_HOME/sessions/fixture/rollout-fixture.jsonl"
  sprint=$(bash "$REAL_ROUTER" sprint | bash "$REAL_ROUTER" sprint-render)
  export STUB_SPRINT="$sprint"
  export STUB_BAND=$(bash "$REAL_ROUTER" band --peek)
  export STUB_ADVISORY=$(bash "$REAL_ROUTER" advisory --peek)
  export STUB_BALANCE=$(bash "$REAL_ROUTER" balance)
  export STUB_FC_CLAUDE=$(bash "$REAL_ROUTER" forecast)
  export STUB_FC_CODEX=$(MEGAVIBE_ROUTER_PROVIDER=codex bash "$REAL_ROUTER" forecast)
  o=$(ev SessionStart | run | ctx)
  check "real sprint $sample: reserve, unit limit and re-read survive the relay" '[[ "$o" == *"keep one point of the spare in reserve"* ]] && [[ "$o" == *"keep each unit to about 30 minutes or less"* ]] && [[ "$o" == *"re-read it before the next unit"* ]]'
  check "real sprint $sample: the entire sprint advice is relayed" '[ -n "$sprint" ] && [[ "$o" == *"$sprint"* ]]'
done
# Two full sentences exceed the ordinary share; both must remain intact.
second=$(printf '%s\n' 'codex|sprint|1.0|90|90|9|9|7d|ok|10' | bash "$REAL_ROUTER" sprint-render)
export STUB_SPRINT="$sprint
$second"
o=$(ev SessionStart | run | ctx)
check 'both sprinting providers retain their complete instructions' '[[ "$o" == *"$sprint"* ]] && [[ "$o" == *"$second"* ]] && [[ "$o" != *"usage balance:"* ]]'
# The picked side losing its room for optional work replaces the earlier lean advice (balance keeps naming the side).
reset
export STUB_BALANCE='claude|usage balance: lean sentence. Lean optional work (digests, exploration, second opinions) on the Claude subagents for equal task costs.'
o=$(ev PreToolUse | run | ctx)
check 'room: the lean advice is told' '[[ "$o" == *"Lean optional work"* ]]'
export STUB_BALANCE='claude|usage balance: defer sentence. Neither subscription has room for optional work by this measure: defer it until a reset; a unit that must run goes to the Claude subagents.'
o=$(ev PreToolUse | run | ctx)
check 'room lost, same side: the defer advice replaces the lean advice' '[[ "$o" == *"defer it until a reset"* ]] && [[ "$(cat "$FLAG")" == *claude-defer* ]]'
check 'room lost: told as a retraction, which is never cut' '[[ "$o" == *"usage router: The earlier balance advice no longer applies: the picked subscription has no room"* ]]'
# room back, with complete sprint instructions filling the share: the change is still told (retractions are never cut)
export STUB_SPRINT="$(printf 'claude|sprint|2.5|90|95|3|1.2|6h+24h||\ncodex|sprint|1.0|90|95|3|1.2|6h+24h||\n' | bash "$REPO/scripts/usage-route.sh" sprint-render)"   # two real sentences: they fill the share
export STUB_BALANCE='claude|usage balance: lean sentence. Lean optional work (digests, exploration, second opinions) on the Claude subagents for equal task costs.'
o=$(ev PreToolUse | run | ctx)
check 'room back under a full sprint share: both sprint sentences and the protected change line are relayed' '[[ "$o" == *"lean optional work on the Claude subagents now"* ]] && [[ "$o" == *"usage sprint: Claude "* ]] && [[ "$o" == *"usage sprint: Codex "* ]]'
export STUB_BALANCE='claude|usage balance: defer sentence. The picked subscription has no room for optional work by this measure: defer it until a reset; a unit that must run goes to the Claude subagents.'
o=$(ev PreToolUse | run | ctx)
o=$(ev PreToolUse | run | ctx)
check 'room still lost: quiet' '[ -z "$o" ]'
unset STUB_SPRINT; ev PreToolUse | run >/dev/null   # the sprint ending is its own message
export STUB_BALANCE='-|'
o=$(ev PreToolUse | run | ctx)
check 'from defer to no reading: the earlier advice is retracted' '[[ "$o" == *"no longer applies"* ]]'
printf 'usage-advisory: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
