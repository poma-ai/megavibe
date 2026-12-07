#!/bin/bash
# The status line records a redemption mark when its own session sees the weekly reading fall inside one window,
# and never otherwise. The hand-written sequences cover a credit seen by several sessions, a session catching
# up from an old level, a new window whose first reading is stale, a fresh session, a small fall, a weekly reset.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/statusline-redeem.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
unset MEGAVIBE_USAGE_MARKS MEGAVIBE_NOW MEGAVIBE_AUTO_REDEEM
mkdir -p "$T/proj"
cd "$T/proj"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
NOW=$(date +%s); R1=$((NOW + 200000)); R0=$((R1 - 604800)); FH=$((NOW + 3600))
# home NAME: a fresh megavibe home for one scenario
home() { export MEGAVIBE_HOME="$T/$1"; mkdir -p "$MEGAVIBE_HOME/scripts"; cp "$REPO/scripts/usage-route.sh" "$MEGAVIBE_HOME/scripts/"; }
# sl SESSION USED [RESET]: one status line refresh of that session
sl() { printf '{"session_id":"%s-0000-0000-0000-000000000000","model":{"id":"m","display_name":"M"},"rate_limits":{"seven_day":{"used_percentage":%s,"resets_at":%s},"five_hour":{"used_percentage":1,"resets_at":%s}}}' "$1" "$2" "${3:-$R1}" "$FH" | bash "$REPO/template/statusline.sh" >/dev/null; }
marks() { local f="$MEGAVIBE_HOME/usage/claude-redeemed.jsonl"; [ -f "$f" ] && wc -l < "$f" | tr -d ' ' || echo 0; }

home credit
sl aaaaaaaa 97; sl aaaaaaaa 98; sl bbbbbbbb 97; sl bbbbbbbb 98
check 'climbing readings write no mark' '[ "$(marks)" = 0 ]'
sleep 1
sl aaaaaaaa 0
check 'a fall inside the window writes one mark' '[ "$(marks)" = 1 ] && jq -e ".t > 0 and (.st | type) == \"object\"" "$MEGAVIBE_HOME/usage/claude-redeemed.jsonl" >/dev/null'
sl aaaaaaaa 0; sl aaaaaaaa 1
check 'later readings after the fall write nothing more' '[ "$(marks)" = 1 ]'
sl bbbbbbbb 0
check 'a second session seeing the credit after the first one recorded it writes none' '[ "$(marks)" = 1 ]'
check 'the router reads the new level' '[ "$(MEGAVIBE_USAGE_STATE="$T/st.json" bash "$MEGAVIBE_HOME/scripts/usage-route.sh" status --peek | cut -d"|" -f2)" = 1 ]'

home catchup
sl cccccccc 47; sl cccccccc 48; sl dddddddd 71; sl dddddddd 72
sl cccccccc 48
sl dddddddd 48
check 'a session catching up from an old level to what others already read is no credit' '[ "$(marks)" = 0 ]'

home window
sl eeeeeeee 98 "$R0"; sl eeeeeeee 99 "$R0"
sl eeeeeeee 25 "$R1"; sl eeeeeeee 0 "$R1"
check 'a new window whose first reading is stale (not the old value) and then drops is no credit' '[ "$(marks)" = 0 ]'
sl ffffffff 25 "$R0"; sl ffffffff 25 "$R1"; sl ffffffff 0 "$R1"
check 'a new window opening on the old value and dropping is no credit' '[ "$(marks)" = 0 ]'
sl gggggggg 80 "$R0"; sl gggggggg 81 "$R0"; sl gggggggg 0 "$R1"
check 'the weekly reset (a new reset time) is no credit' '[ "$(marks)" = 0 ]'

home small
sl hhhhhhhh 0; sl hhhhhhhh 4
check 'a fresh session writes no mark' '[ "$(marks)" = 0 ]'
sl iiiiiiii 49; sl iiiiiiii 50; sl iiiiiiii 48
check 'a fall of under 5 points is no credit' '[ "$(marks)" = 0 ]'
sl jjjjjjjj 98
sl jjjjjjjj 1
check 'a fall from a first reading (possibly cached) is not trusted' '[ "$(marks)" = 0 ]'

home off
sl kkkkkkkk 59; sl kkkkkkkk 60; MEGAVIBE_AUTO_REDEEM=0 sl kkkkkkkk 1
check 'MEGAVIBE_AUTO_REDEEM=0 writes no mark' '[ "$(marks)" = 0 ]'

# a session that cannot write a mark (its only reading so far is its first) is no evidence that one was written
home untrusted
sl xxxxxxxx 79; sl xxxxxxxx 80; sl yyyyyyyy 80; sleep 1
sl yyyyyyyy 5
sl xxxxxxxx 5
check 'an untrusted session already at the new level does not stop the first trusted observer from recording' '[ "$(marks)" = 1 ]'
home freshafter
sl xxxxxxxx 79; sl xxxxxxxx 80; sleep 1
sl zzzzzzzz 3
sl xxxxxxxx 4
check 'a session started after the credit does not stop the first trusted observer from recording' '[ "$(marks)" = 1 ]'

# a second credit later in the window, seen by a session whose old level no other session shows any more
home second
sl llllllll 69; sl llllllll 70; sl llllllll 1
check 'first credit recorded' '[ "$(marks)" = 1 ]'
sl llllllll 89; sl llllllll 90; sl mmmmmmmm 89; sl mmmmmmmm 90; sl mmmmmmmm 0
check 'a second credit is recorded too' '[ "$(marks)" = 2 ]'

# a mark that could not be written is retried at the next refresh
home retry
printf '#!/bin/bash\nexit 1\n' > "$MEGAVIBE_HOME/scripts/usage-route.sh"
sl rrrrrrrr 79; sl rrrrrrrr 80; sl rrrrrrrr 2
check 'a failed mark leaves nothing written' '[ "$(marks)" = 0 ]'
cp "$REPO/scripts/usage-route.sh" "$MEGAVIBE_HOME/scripts/"
sl rrrrrrrr 3
check 'the next refresh sees the fall again and writes the mark' '[ "$(marks)" = 1 ]'

home smalldecline
sl eeeeeeee 80; sl eeeeeeee 79; sl eeeeeeee 5
check 'a small decline from an untrusted first reading leaves it untrusted, so the later fall writes no mark' '[ "$(marks)" = 0 ]'

home unreadable
sl cccccccc 47; sl cccccccc 48; sl dddddddd 71; sl dddddddd 72
chmod 200 "$MEGAVIBE_HOME/usage/claude.jsonl"
sl dddddddd 48
chmod 600 "$MEGAVIBE_HOME/usage/claude.jsonl"
check 'an unreadable history writes no mark (a catch-up it cannot rule out)' '[ "$(marks)" = 0 ]'

home fifo
sl aaaaaaaa 79; sl aaaaaaaa 80
mv "$MEGAVIBE_HOME/usage/claude.jsonl" "$MEGAVIBE_HOME/usage/claude.jsonl.keep"; mkfifo "$MEGAVIBE_HOME/usage/claude.jsonl"
rc=0; perl -e 'alarm 6; exec @ARGV' bash -c 'printf "{\"session_id\":\"aaaaaaaa-0000-0000-0000-000000000000\",\"model\":{\"id\":\"m\",\"display_name\":\"M\"},\"rate_limits\":{\"seven_day\":{\"used_percentage\":2,\"resets_at\":%s},\"five_hour\":{\"used_percentage\":1,\"resets_at\":%s}}}" "$1" "$2" | bash "$3" >/dev/null' _ "$R1" "$FH" "$REPO/template/statusline.sh" || rc=$?
check 'a FIFO in place of the history does not block the status line' '[ "$rc" = 0 ]'
check 'and writes no mark' '[ "$(marks)" = 0 ]'
rm -f "$MEGAVIBE_HOME/usage/claude.jsonl"; mv "$MEGAVIBE_HOME/usage/claude.jsonl.keep" "$MEGAVIBE_HOME/usage/claude.jsonl"

home clean
for i in 1 2 3 4 5 6 7; do printf '1 1 0\n' > "$MEGAVIBE_HOME/../clean/.x"; done
mkdir -p "$MEGAVIBE_HOME/usage"
for i in 1 2 3 4 5 6 7; do printf '1 1 0\n' > "$MEGAVIBE_HOME/usage/.sd-last.old$i"; touch -t 202001010000 "$MEGAVIBE_HOME/usage/.sd-last.old$i"; done
sl ssssssss 10
check 'files of ended sessions are removed, a few per write' '[ "$(ls -a "$MEGAVIBE_HOME/usage" | grep -c "^\.sd-last\.old")" = 2 ]'
check 'nothing written into the project' '[ -z "$(ls -A "$T/proj")" ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
