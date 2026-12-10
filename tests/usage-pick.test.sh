#!/bin/bash
# /bin/bash tests/usage-pick.test.sh — fixtures only: the forecast rows and the credit list are stubbed.
# Covers `usage-route.sh pick` (the per-unit allocation rule), `balance` agreeing with it, and `megavibe usage pick`.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/usage-pick.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
NOW=2000000040
mkdir -p "$T/home" "$T/mv/usage" "$T/scripts" "$T/quota"
export HOME="$T/home" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW=$NOW MEGAVIBE_QUOTA_DIR="$T/quota"
export MEGAVIBE_USAGE_FILE="$T/mv/usage/claude.jsonl" MEGAVIBE_USAGE_STATE="$T/mv/usage/state.json"
export MEGAVIBE_CODEX_HOME="$T/codex" MEGAVIBE_CODEX_STATE="$T/mv/usage/codex-state.json" MEGAVIBE_USER_SETTINGS="$T/settings.json"
unset MEGAVIBE_USAGE_TARGET MEGAVIBE_ROUTER_PROVIDER
# The real router with its forecast mode replaced by the fixture rows; the credit helper beside it prints PICK_CREDITS.
{
  cat <<'STUB'
if [ "${1:-}" = forecast ]; then
  if [ "${MEGAVIBE_ROUTER_PROVIDER:-claude}" = codex ]; then printf '%s\n' "$PICK_CODEX"; else printf '%s\n' "$PICK_CLAUDE"; fi
  exit 0
fi
STUB
  cat "$REPO/scripts/usage-route.sh"
} > "$T/scripts/usage-route.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "${PICK_CREDITS:-{\\"credits\\": []\\}}"\n' > "$T/scripts/quota-resets.sh"
R="$T/scripts/usage-route.sh"

# row PROVIDER USED FORECAST DAYS_LEFT [FRESHNESS [FIVE_HOUR FIVE_HOUR_FRESHNESS]]: a forecast line with the budget fields filled
row() {
  local pts ppd; pts=$(awk -v u="$2" 'BEGIN { p = 95 - u; print (p > 0 ? p : 0) }'); ppd=$(awk -v p="$pts" -v d="$4" 'BEGIN { print p / d }')
  printf '%s|%s|0|%s|0|0|elapsed-window||%s|%s|%s|estimate|%s|%s|%s\n' "$1" "$2" "$3" "$pts" "$4" "$ppd" "${5:-fresh}" "${6:-}" "${7:-missing}"
}
credit() { printf '{"credits": [{"id": "c1", "provider": "%s", "window": "%s", "status": "%s", "expires_at": %s}]}' "$1" "$2" "$3" "$4"; }
U='|||||||||||unavailable|unavailable||missing'   # an unreadable side: no used, no budget
side() { printf '%s' "${1%% *}"; }

# name | claude row | codex row | credits | expected side | expected text in the reason
cases=(
  "today's figures: the larger daily budget wins although both forecasts are over 100|$(row claude 55 111 4.0)|$(row codex 68 165 5.4)||claude|more points left per day"
  "both over the target: the lower forecast wins|$(row claude 97 120 3)|$(row codex 96 105 2)||codex|both at or over the target; lower forecast"
  "both over the target, forecasts unknown: the lower used percent wins|$(row claude 97 '' 3)|$(row codex 98 '' 2)||claude|lower used percent"
  "Codex unknown (no fresh reading): Claude, and says so|$(row claude 90 140 1)|codex$U||claude|Codex is unknown"
  "Claude unknown: Codex|claude$U|$(row codex 70 99 3)||codex|Claude is unknown"
  "the only readable side is picked even at 100|$(row claude 100 100 1)|codex$U||claude|only readable side"
  "backstop: a side at 100 is not picked while the other is below, whatever the forecasts|$(row claude 100 100 1)|$(row codex 96 300 5)||codex|backstop"
  "both at 100: the lower forecast|$(row claude 100 101 1)|$(row codex 100 130 2)||claude|lower forecast"
  "a hot five-hour window yields to the other side|$(row claude 20 60 3 fresh 90 fresh)|$(row codex 80 99 5)||codex|five-hour"
  "a stale five-hour reading yields to the other side|$(row claude 20 60 3 fresh 40 stale)|$(row codex 80 99 5)||codex|five-hour"
  "a hot five-hour window does not send work to a side past its target|$(row claude 30 60 3 fresh 90 fresh)|$(row codex 99 120 5)||claude|more points left per day"
  "a hot five-hour window on the side with room still beats a side past its target|$(row claude 99.9 110 1)|$(row codex 40 80 5 fresh 88 fresh)||codex|more points left per day"
  "a hot five-hour window does not send work to a side with almost nothing left|$(row claude 50 80 3 fresh 90 fresh)|$(row codex 94.9 99 3)||claude|more points left per day"
  "a credit does not make a side past its target eligible under the five-hour rule|$(row claude 40 70 1 fresh 90 fresh)|$(row codex 99 120 5)|$(credit codex weekly available $((NOW + 3600)))|claude|more points left per day"
  "no credit: the larger daily budget|$(row claude 80 110 2)|$(row codex 60 140 5)||claude|more points left per day"
  "a Codex credit lapsing before its reset counts as capacity|$(row claude 80 110 2)|$(row codex 60 140 5)|$(credit codex weekly available $((NOW + 86400)))|codex|more points left per day"
  "a credit outlasting the reset does not count|$(row claude 80 110 2)|$(row codex 60 140 5)|$(credit codex weekly available $((NOW + 6 * 86400)))|claude|more points left per day"
  "an expired credit does not count|$(row claude 80 110 2)|$(row codex 60 140 5)|$(credit codex weekly expired $((NOW - 60)))|claude|more points left per day"
  "a five-hour credit does not count|$(row claude 80 110 2)|$(row codex 60 140 5)|$(credit codex five-hour available $((NOW + 86400)))|claude|more points left per day"
  "a side ranked first only by its credit hands the unit to the other side with room|$(row claude 99 130 2)|$(row codex 90 100 5)|$(credit claude weekly available $((NOW + 3600)))|codex|redeem the Claude credit to use it"
  "the late-review example: Claude 97% with a credit lapsing in 1 h, Codex 50% with 3 days|$(row claude 97 120 3)|$(row codex 50 80 3)|$(credit claude weekly available $((NOW + 3600)))|codex|redeem the Claude credit to use it"
  "exactly at the target with a credit counts as no room: the unit goes to the other side|$(row claude 95 110 2)|$(row codex 50 80 5)|$(credit claude weekly available $((NOW + 3600)))|codex|redeem the Claude credit to use it"
  "a credit side stays when the other side has no room either, with the redeem hint|$(row claude 99 130 2)|$(row codex 99.5 100 5)|$(credit claude weekly available $((NOW + 3600)))|claude|redeem the Claude credit to use it"
  "a credit side stays when the other side is hot in its five-hour window|$(row claude 99 130 2)|$(row codex 50 80 5 fresh 90 fresh)|$(credit claude weekly available $((NOW + 3600)))|claude|redeem the Claude credit to use it"
  "a tie up to float noise: the lower forecast|claude|94|0|98.1|0|0|elapsed-window||1|0.2916666666666667|3.4285714285714284|estimate|fresh||missing|codex|90|0|113.7|0|0|elapsed-window||5|1.4583333333333333|3.428571428571429|estimate|fresh||missing||claude|lower forecast"
  "a reading seconds before its reset (days in exponent notation) is still readable|claude|40|0|40|0|0|elapsed-window||55|3.472222222222222e-05|1584000|estimate|fresh||missing|$(row codex 70 99 2.5)||claude|more points left per day"
  "a tie in daily budget: the lower forecast|$(row claude 55 100 4)|$(row codex 55 120 4)||claude|equal points left per day; lower forecast"
)
for c in "${cases[@]}"; do
  IFS='|' read -r name _ <<<"$c"
  rest="${c#*|}"
  # rows are 15 fields each; split on the field count, not on a delimiter that the rows themselves contain
  cl=$(printf '%s' "$rest" | cut -d'|' -f1-15); xr=$(printf '%s' "$rest" | cut -d'|' -f16-30); tail=$(printf '%s' "$rest" | cut -d'|' -f31-)
  IFS='|' read -r cr want text <<<"$tail"
  o=$(PICK_CLAUDE="$cl" PICK_CODEX="$xr" PICK_CREDITS="${cr:-}" bash "$R" pick)
  check "pick: $name" '[ "$(side "$o")" = "$want" ] && [[ "$o" == *"$text"* ]] && [ "$(printf "%s\n" "$o" | wc -l | tr -d " ")" = 1 ]'
  b=$(PICK_CLAUDE="$cl" PICK_CODEX="$xr" PICK_CREDITS="${cr:-}" bash "$R" balance)
  check "balance agrees with pick: $name" '[ "${b%%|*}" = "$want" ]'
done

# Neither side readable: no side is invented.
o=$(PICK_CLAUDE="claude$U" PICK_CODEX="codex$U" bash "$R" pick)
check 'pick: neither side readable gives "-" with a reason' '[[ "$o" == "- no fresh weekly reading"* ]]'
check 'balance: neither side readable gives no preference' '[ "$(PICK_CLAUDE="claude$U" PICK_CODEX="codex$U" bash "$R" balance)" = "-|" ]'

# Balance wording: optional work leans when the picked side has room, is deferred when no side has.
b=$(PICK_CLAUDE="$(row claude 55 111 4.0)" PICK_CODEX="$(row codex 68 165 5.4)" bash "$R" balance)
check 'balance with room: lean optional work' '[[ "$b" == "claude|"*"Lean optional work"* ]]'
b=$(PICK_CLAUDE="$(row claude 97 120 3)" PICK_CODEX="$(row codex 96 105 2)" bash "$R" balance)
check 'balance with both over the target: names a side and says to defer optional work (no silent -)' '[[ "$b" == "codex|"*"defer it until a reset"*"goes to Codex"* ]]'
b=$(PICK_CLAUDE="claude|40|0|40|0|0|elapsed-window||55|3.472222222222222e-05|1584000|estimate|fresh||missing" PICK_CODEX="$(row codex 70 99 2.5)" bash "$R" balance)
check 'balance: exponent-notation days still render the budget' '[[ "$b" == "claude|usage balance: Claude 40% used; 55.00 points"* ]]'

# A credit ranks a side over the target first, but gives it no room for optional work (redeeming is a manual step).
b=$(PICK_CLAUDE="$(row claude 99 130 2)" PICK_CODEX="$(row codex 99.5 100 5)" PICK_CREDITS="$(credit claude weekly available $((NOW + 3600)))" bash "$R" balance)
check 'balance: a credit side with no room anywhere else names it, defers optional work and gives the redeem hint' '[[ "$b" == "claude|"*"defer it until a reset"*"redeem the Claude credit to use it"* ]]'
b=$(PICK_CLAUDE="$(row claude 97 120 3)" PICK_CODEX="$(row codex 50 80 3)" PICK_CREDITS="$(credit claude weekly available $((NOW + 3600)))" bash "$R" balance)
check 'balance: the late-review example leans optional work on Codex, nothing deferred, and keeps the redeem hint' '[[ "$b" == "codex|"*"Lean optional work"*"does not move. Redeem the Claude credit to use it." ]] && [[ "$b" != *"defer it"* ]]'

# A side at 100 never has room, even with a target configured above 100; at exactly 1 actual point a day a credit
# does not push the five-hour rule over by float residue.
b=$(MEGAVIBE_USAGE_TARGET=101 PICK_CLAUDE="claude|100|0|100|0|0|elapsed-window||1|3|0.3333333333333333|estimate|fresh||missing" PICK_CODEX="codex$U" bash "$R" balance)
check 'balance: 100% used with a target above 100 names the side and defers' '[[ "$b" == "claude|"*"defer it until a reset"* ]]'
o=$(MEGAVIBE_USAGE_TARGET=97 PICK_CLAUDE="claude|94|0|97|0|0|elapsed-window||3|3|1|estimate|fresh||missing" PICK_CODEX="codex|10|0|50|0|0|elapsed-window||87|5|17.4|estimate|fresh|90|fresh" PICK_CREDITS="$(credit claude weekly available $((NOW + 86400)))" bash "$R" pick)
check 'pick: exactly 1 actual point a day plus a credit keeps the five-hour rule' '[ "$(side "$o")" = claude ]'

# A damaged credit list adds nothing.
o=$(PICK_CLAUDE="$(row claude 80 110 2)" PICK_CODEX="$(row codex 60 140 5)" PICK_CREDITS='not json' bash "$R" pick)
check 'pick: a damaged credit list counts no credit' '[ "$(side "$o")" = claude ]'

# A credit helper that never answers is cut off and counts no credit.
printf '#!/bin/bash\nexec sleep 30\n' > "$T/scripts/quota-resets.sh.slow"
mv "$T/scripts/quota-resets.sh" "$T/scripts/quota-resets.sh.ok"; mv "$T/scripts/quota-resets.sh.slow" "$T/scripts/quota-resets.sh"
s0=$(date +%s); o=$(PICK_CLAUDE="$(row claude 80 110 2)" PICK_CODEX="$(row codex 60 140 5)" bash "$R" pick); s1=$(date +%s)
check 'pick: a hung credit helper is cut off within seconds and counts no credit' '[ "$(side "$o")" = claude ] && [ $((s1 - s0)) -lt 10 ]'
mv "$T/scripts/quota-resets.sh.ok" "$T/scripts/quota-resets.sh"

# Pick never writes routing state.
check 'pick and balance write no routing state' '[ ! -e "$MEGAVIBE_USAGE_STATE" ] && [ ! -e "$MEGAVIBE_CODEX_STATE" ]'

# The real router with no usage data at all: "-", never a side.
o=$(bash "$REPO/scripts/usage-route.sh" pick)
check 'real router, no data: "-"' '[[ "$o" == "- "* ]]'

# `megavibe usage pick` against the current router and against an older one without the mode.
mkdir -p "$T/mvi/scripts" "$T/mvi/usage" "$T/mvold/scripts" "$T/mvold/usage"
cp "$REPO/megavibe" "$T/mvi/megavibe"; cp "$R" "$T/mvi/scripts/usage-route.sh"; cp "$T/scripts/quota-resets.sh" "$T/mvi/scripts/"
o=$(PICK_CLAUDE="$(row claude 55 111 4.0)" PICK_CODEX="$(row codex 68 165 5.4)" MEGAVIBE_HOME="$T/mvi" /bin/bash "$T/mvi/megavibe" usage pick 2>/dev/null); rc=$?
check 'megavibe usage pick: the pick line, exit 0' '[ "$rc" = 0 ] && [[ "$o" == "claude more points left per day"* ]]'
cat > "$T/mvold/scripts/usage-route.sh" <<'OLDR'
#!/bin/bash
[ "${2:-}" = "--peek" ] || echo touched > "${MEGAVIBE_HOME:-/nonexistent}/usage/route-state.json"
echo "over|sonnet|medium|7d 90% used"
OLDR
cp "$REPO/megavibe" "$T/mvold/megavibe"
e=$(MEGAVIBE_HOME="$T/mvold" /bin/bash "$T/mvold/megavibe" usage pick 2>&1 >/dev/null); rc=$?
check 'megavibe usage pick with an older router: refuses, exit 1, no state written' '[ "$rc" = 1 ] && [[ "$e" == *"no pick"* ]] && [ ! -e "$T/mvold/usage/route-state.json" ]'

printf 'usage-pick: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
