#!/bin/bash
# /bin/bash tests/compaction-channels.test.sh
# PreCompact stdout as preservation instructions, the Compact Instructions
# section, and rehydration that is required only when the session's working
# context is missing or older than the durable state it summarises.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOKS="$REPO/template/.claude/hooks"
T=$(mktemp -d "${TMPDIR:-/tmp}/compaction-channels.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME/.megavibe"
export MEGAVIBE_WATCHER=0 CLAUDE_CODE_SESSION_ID=""
PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

SID="0123abcd-4567-89ef-0123-456789abcdef"
S12=${SID:0:12}
MARK="PLANTED-PROJECT-TEXT-7f3e"

stamp() { # stamp FILE SECONDS_AGO
  local t=$(( $(date +%s) - $2 )) s
  s=$(date -r "$t" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$t" +%Y%m%d%H%M.%S)
  touch -t "$s" "$1"
}

newproj() { # newproj NAME -> prints dir; a populated .agent/ with planted text
  local p="$T/$1"
  mkdir -p "$p/.agent/events" "$p/.agent/LOGS" "$p/.agent/sessions/$SID" "$p/megavibe-deliverables"
  for i in $(seq 1 15); do echo "line $i $MARK" >> "$p/.agent/FULL_CONTEXT.md"; done
  printf '# Decisions\nDECISION: %s\n' "$MARK" > "$p/.agent/DECISIONS.md"
  printf '## 0. Where we stand (2020-01-01)\n%s\n' "$MARK" > "$p/.agent/TASKS.md"
  printf 'lesson %s\n' "$MARK" > "$p/.agent/LESSONS.md"
  printf 'DECISION: %s\n' "$MARK" > "$p/.agent/events/20200101T000000Z-x-000001.md"
  printf '## Now\n%s\n\n## Asked for\nAsk | Date | File | Mirror | State\n|---|---|---|---|---|\n%s | 2020-01-01 | x.md | | open\n' "$MARK" "$MARK" > "$p/megavibe-deliverables/STATUS.md"
  for f in "$p/.agent/FULL_CONTEXT.md" "$p/.agent/DECISIONS.md" "$p/.agent/TASKS.md" \
           "$p/.agent/LESSONS.md" "$p/.agent/events/"*.md "$p/megavibe-deliverables/STATUS.md"; do
    stamp "$f" 7200
  done
  echo "$p"
}
wc_file() { echo "$1/.agent/sessions/$SID/WORKING_CONTEXT.md"; }

precompact() { # precompact DIR [extra-json] -> stdout
  (cd "$1" && printf '{"session_id":"%s","transcript_path":"/x/%s.jsonl","hook_event_name":"PreCompact","trigger":"auto","custom_instructions":null%s}' \
    "$SID" "$SID" "${2:-}" | /bin/bash "$HOOKS/on-pre-compact.sh" 2>/dev/null)
}
oncompact() { # oncompact DIR -> additionalContext
  (cd "$1" && printf '{"session_id":"%s","transcript_path":"/x/%s.jsonl","source":"compact"}' "$SID" "$SID" \
    | /bin/bash "$HOOKS/on-compact.sh" 2>/dev/null) | jq -r '.hookSpecificOutput.additionalContext // empty'
}
flag() { [ -f "$1/.agent/LOGS/.needs-rehydration.$S12" ]; }
# PreCompact reports its freshness judgment on stdout and sets no flag; only
# on-compact.sh (SessionStart:compact) sets it.
pre_wc() { printf '%s' "$PRE" | grep -q "working context $1\."; }

# --- 1. PreCompact stdout: plain-text preservation instructions -------------
P=$(newproj pc1); echo "wc" > "$(wc_file "$P")"
OUT=$(precompact "$P")
check "precompact: stdout is not empty" '[ -n "$OUT" ]'
check "precompact: stdout is plain text, not JSON" '! printf "%s" "$OUT" | jq -e . >/dev/null 2>&1'
check "precompact: under the 10,000-character cap" '[ "${#OUT}" -lt 10000 ]'
check "precompact: names the working context path" 'printf "%s" "$OUT" | grep -qF ".agent/sessions/$SID/WORKING_CONTEXT.md"'
check "precompact: names the event log" 'printf "%s" "$OUT" | grep -qF ".agent/events/"'
check "precompact: asks to keep running background work with ids" 'printf "%s" "$OUT" | grep -qi "background"'
check "precompact: asks to keep open decisions" 'printf "%s" "$OUT" | grep -qi "decision"'
check "precompact: asks to keep the next step" 'printf "%s" "$OUT" | grep -qi "next step"'
check "precompact: carries no project-file text" '! printf "%s" "$OUT" | grep -qF "$MARK"'
check "precompact: alert file still written" 'ls "$P"/.agent/LOGS/pre-compact-alert.*.md >/dev/null 2>&1'

OUTSUB=$(precompact "$P" ',"agent_id":"a1"')
check "precompact: a subagent's compaction gets no session instructions" '[ -z "$OUTSUB" ]'

Q="$T/plain"; mkdir -p "$Q"
OUTQ=$(cd "$Q" && echo '{"session_id":"x"}' | /bin/bash "$HOOKS/on-pre-compact.sh" 2>/dev/null)
check "precompact: no output without .agent/" '[ -z "$OUTQ" ]'
check "precompact: no files without .agent/" '[ -z "$(ls -A "$Q")" ]'
OUTQ=$(cd "$Q" && echo '{"session_id":"x","source":"compact"}' | /bin/bash "$HOOKS/on-compact.sh" 2>/dev/null)
check "oncompact: no output without .agent/" '[ -z "$OUTQ" ]'
check "oncompact: no files without .agent/" '[ -z "$(ls -A "$Q")" ]'

BADSID='../../x'
OUTB=$(cd "$P" && printf '{"session_id":"%s","trigger":"auto"}' "$BADSID" | /bin/bash "$HOOKS/on-pre-compact.sh" 2>/dev/null)
check "precompact: unsafe session id never reaches the path" '! printf "%s" "$OUTB" | grep -qF "../"'

# --- 2. Freshness: stale = missing, empty, or older than the durable state ---
# Fresh: written after every event and register, even if hours old.
P=$(newproj fresh); W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 5400
PRE=$(precompact "$P")
check "fresh(pre): no rehydration flag for an old WC newer than all events" '! flag "$P"'
check "fresh(pre): reports a fresh WC" 'pre_wc fresh'
MSG=$(oncompact "$P")
check "fresh(post): no rehydration flag" '! flag "$P"'
check "fresh(post): message says rehydrate is optional" 'printf "%s" "$MSG" | grep -qi "optional"'
check "fresh(post): message says why (no newer events)" 'printf "%s" "$MSG" | grep -qi "newer than every event"'

# Stale: one event newer than a WC written ten minutes ago.
P=$(newproj stale); W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600
echo "later" > "$P/.agent/events/20200101T000100Z-x-000002.md"; stamp "$P/.agent/events/20200101T000100Z-x-000002.md" 60
PRE=$(precompact "$P")
check "stale(pre): reports stale when an event is newer than the WC, sets no flag" 'pre_wc stale && ! flag "$P"'
MSG=$(oncompact "$P")
check "stale(post): flag set" 'flag "$P"'
check "stale(post): message requires /rehydrate" 'printf "%s" "$MSG" | grep -q "Run /rehydrate"'
check "stale(post): message counts the newer events" 'printf "%s" "$MSG" | grep -q "1 event"'
check "stale(post): no project-file text" '! printf "%s" "$MSG" | grep -qF "$MARK"'

# Stale: a register (TASKS.md) changed after the WC.
P=$(newproj reg); W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600; stamp "$P/.agent/TASKS.md" 30
PRE=$(precompact "$P")
check "register(pre): reports stale when TASKS.md is newer than the WC" 'pre_wc stale'
oncompact "$P" >/dev/null
check "register(post): flag set" 'flag "$P"'

# Missing and empty WC.
P=$(newproj missing)
PRE=$(precompact "$P")
check "missing(pre): reports a missing WC, sets no flag" 'pre_wc missing && ! flag "$P"'
MSG=$(oncompact "$P")
check "missing(post): flag set" 'flag "$P"'
check "missing(post): message says no working context" 'printf "%s" "$MSG" | grep -qi "no working context"'
P=$(newproj empty); : > "$(wc_file "$P")"
oncompact "$P" >/dev/null
check "empty(post): flag set" 'flag "$P"'

# Legacy project without an event log: FULL_CONTEXT.md written after the WC.
P=$(newproj legacy); rm -r "$P/.agent/events"
W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600; stamp "$P/.agent/FULL_CONTEXT.md" 30
PRE=$(precompact "$P")
check "legacy(pre): FULL_CONTEXT.md newer than the WC is stale without an event log" 'pre_wc stale'
oncompact "$P" >/dev/null
check "legacy(post): flag set" 'flag "$P"'
P=$(newproj legacy2); rm -r "$P/.agent/events"
W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600
oncompact "$P" >/dev/null
check "legacy(post): fresh when nothing is newer" '! flag "$P"'

# Canonical WC stale, legacy 12-char WC fresh: both hooks judge the canonical one.
P=$(newproj split); W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600
mkdir -p "$P/.agent/sessions/$S12"; echo "old" > "$P/.agent/sessions/$S12/WORKING_CONTEXT.md"
echo "later" > "$P/.agent/events/20200101T000100Z-x-000002.md"; stamp "$P/.agent/events/20200101T000100Z-x-000002.md" 60
PRE=$(precompact "$P")
check "split(pre): canonical WC decides, not the legacy one" 'pre_wc stale'

# A failure before the list still hands the compaction a fixed list.
H="$T/brokenhooks"; mkdir -p "$H"; cp "$HOOKS"/*.sh "$H"/
awk '{print} /^INPUT=\$\(cat\)$/{print "false"}' "$HOOKS/on-pre-compact.sh" > "$H/on-pre-compact.sh"
check "fault injection applied" 'grep -qx false "$H/on-pre-compact.sh"'
P=$(newproj broken)
OUT=$(cd "$P" && printf '{"session_id":"%s","trigger":"auto"}' "$SID" | /bin/bash "$H/on-pre-compact.sh" 2>/dev/null); RC=$?
check "error path: exits 0" '[ "$RC" -eq 0 ]'
check "error path: still prints the preservation list" 'printf "%s" "$OUT" | grep -q "Megavibe preservation instructions"'
check "error path: list printed once" '[ "$(printf "%s\n" "$OUT" | grep -c "Megavibe preservation instructions")" -eq 1 ]'
check "error path: no project text" '! printf "%s" "$OUT" | grep -qF "$MARK"'

# The two copies of wc_state must stay identical.
fn() { sed -n '/^wc_state() {/,/^}/p' "$1"; }
check "wc_state identical in both hooks" '[ -n "$(fn "$HOOKS/on-compact.sh")" ] && [ "$(fn "$HOOKS/on-compact.sh")" = "$(fn "$HOOKS/on-pre-compact.sh")" ]'

# --- 2b. The rehydrate alarm needs an actual compaction ----------------------
# PreCompact can fire with no compaction after it (an attempt that fails or is
# cancelled: seen in a real transcript, PreCompact logged mid-turn with no
# compact boundary and no SessionStart:compact). The reminder and the Stop
# block must then stay quiet; a real compaction must still raise both. Only
# on-compact.sh (SessionStart:compact) arms them; nothing reads the transcript.
TR() { echo "$T/tr-$1.jsonl"; }
pre_tr() { # pre_tr DIR TRANSCRIPT
  (cd "$1" && printf '{"session_id":"%s","transcript_path":"%s","hook_event_name":"PreCompact","trigger":"auto"}' \
    "$SID" "$2" | /bin/bash "$HOOKS/on-pre-compact.sh" >/dev/null 2>&1)
}
tool_call() { # tool_call DIR -> PostToolUse output of log-tool-event.sh, past the grace window
  echo $(( $(date +%s) - 400 )) > "$1/.agent/LOGS/.compact-ts.$S12"
  (cd "$1" && printf '{"session_id":"%s","transcript_path":"/x/%s.jsonl","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"true"},"tool_response":{}}' \
    "$SID" "$SID" | /bin/bash "$HOOKS/log-tool-event.sh" 2>/dev/null)
}
stop_hook() { # stop_hook DIR TRANSCRIPT -> compaction-autopilot.sh Stop output
  (cd "$1" && printf '{"session_id":"%s","transcript_path":"%s","hook_event_name":"Stop","stop_hook_active":false}' \
    "$SID" "$2" | /bin/bash "$HOOKS/compaction-autopilot.sh" 2>/dev/null)
}
boundary() { printf '{"type":"system","subtype":"compact_boundary","content":"Conversation compacted"}\n' >> "$1"; }

# A: PreCompact, then no compaction (the false alarm).
P=$(newproj nocompact); X=$(TR a); printf '{"type":"user"}\n' > "$X"
pre_tr "$P" "$X"
check "no-compact: PreCompact alone sets no rehydration flag" '! flag "$P"'
OUT=$(tool_call "$P")
check "no-compact: no 'Context was compacted' reminder" '! printf "%s" "$OUT" | grep -q "Context was compacted"'
OUT=$(stop_hook "$P" "$X")
check "no-compact: Stop does not block for /rehydrate" '! printf "%s" "$OUT" | grep -q "rehydrate"'
check "no-compact: Stop leaves no rehydration flag" '! flag "$P"'

# B: PreCompact then SessionStart:compact (the true positive).
P=$(newproj realcompact); X=$(TR b); printf '{"type":"user"}\n' > "$X"
pre_tr "$P" "$X"; boundary "$X"; oncompact "$P" >/dev/null
check "real: flag set after SessionStart:compact" 'flag "$P"'
OUT=$(tool_call "$P")
check "real: reminder after the grace window" 'printf "%s" "$OUT" | grep -q "Context was compacted"'
OUT=$(stop_hook "$P" "$X")
check "real: Stop blocks until /rehydrate" 'printf "%s" "$OUT" | jq -e ".decision == \"block\"" >/dev/null 2>&1'

# C: a compact_boundary string nested in a tool result is not a compaction.
P=$(newproj nested); X=$(TR c); printf '{"type":"user"}\n' > "$X"
pre_tr "$P" "$X"
printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"x"}],"structured":{"type":"system","subtype":"compact_boundary"}}]}}' >> "$X"
boundary "$X"
OUT=$(stop_hook "$P" "$X")
check "nested: a compact_boundary in the transcript alone sets no flag" '! flag "$P"'
check "nested: no Stop block" '! printf "%s" "$OUT" | grep -q "rehydrate"'
OUT=$(tool_call "$P")
check "nested: no reminder" '! printf "%s" "$OUT" | grep -q "Context was compacted"'

# D: a failed PreCompact does not re-arm a Stop block already spent on an
# earlier real compaction.
P=$(newproj rearm); X=$(TR e); printf '{"type":"user"}\n' > "$X"
echo 0 > "$P/.agent/LOGS/.needs-rehydration.$S12"; : > "$P/.agent/LOGS/.rehydrate-blocked.$S12"
echo 31 > "$P/.agent/LOGS/.rehydrate-nagcount.$S12"
pre_tr "$P" "$X"
check "rearm: PreCompact keeps the spent Stop block" '[ -f "$P/.agent/LOGS/.rehydrate-blocked.$S12" ]'
OUT=$(stop_hook "$P" "$X")
check "rearm: no second Stop block without a compaction" '! printf "%s" "$OUT" | grep -q "rehydrate"'

# E: a Stop that lands while SessionStart:compact is running, after an earlier
# compaction already reminded and blocked, must not spend the new compaction's
# block before its first reminder. The Stop hook is injected into on-compact.sh
# right after the line that removes the spent block marker.
H2="$T/midhooks"; mkdir -p "$H2"; cp "$HOOKS"/*.sh "$H2"/
awk '{print} /rm -f/ && /rehydrate-blocked/ {print "printf '"'"'{\"session_id\":\"%s\",\"transcript_path\":\"%s\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}'"'"' \"$MID_SID\" \"$MID_TR\" | /bin/bash \"$MID_HOOKS/compaction-autopilot.sh\" > \"$MID_OUT\" 2>/dev/null"}' \
  "$HOOKS/on-compact.sh" > "$H2/on-compact.sh"
check "interleave: injection applied" 'grep -q MID_HOOKS "$H2/on-compact.sh"'
P=$(newproj interleave); X=$(TR f); printf '{"type":"user"}\n' > "$X"
echo 0 > "$P/.agent/LOGS/.needs-rehydration.$S12"; : > "$P/.agent/LOGS/.rehydrate-blocked.$S12"
echo 31 > "$P/.agent/LOGS/.rehydrate-nagcount.$S12"
pre_tr "$P" "$X"; boundary "$X"
(cd "$P" && printf '{"session_id":"%s","transcript_path":"%s","source":"compact"}' "$SID" "$X" \
  | MID_SID="$SID" MID_TR="$X" MID_HOOKS="$H2" MID_OUT="$T/mid.out" /bin/bash "$H2/on-compact.sh" >/dev/null 2>&1)
check "interleave: the injected Stop ran" '[ -f "$T/mid.out" ]'
check "interleave: a Stop during SessionStart:compact does not block" '! grep -q "rehydrate" "$T/mid.out"'
check "interleave: flag set after SessionStart:compact" 'flag "$P"'
OUT=$(tool_call "$P")
check "interleave: the new compaction still reminds" 'printf "%s" "$OUT" | grep -q "Context was compacted"'
OUT=$(stop_hook "$P" "$X")
check "interleave: then the Stop block fires" 'printf "%s" "$OUT" | jq -e ".decision == \"block\"" >/dev/null 2>&1'

# F: an unreadable register while the orientation is built must not cost the
# flag: on-compact.sh is its only writer.
P=$(newproj unreadable); X=$(TR g); printf '{"type":"user"}\n' > "$X"
W=$(wc_file "$P"); echo "wc" > "$W"; stamp "$W" 600; stamp "$P/.agent/TASKS.md" 30
pre_tr "$P" "$X"; boundary "$X"
chmod 000 "$P/.agent/DECISIONS.md"
oncompact "$P" >/dev/null
chmod 644 "$P/.agent/DECISIONS.md"
check "unreadable: flag set although DECISIONS.md could not be read" 'flag "$P"'
OUT=$(tool_call "$P")
check "unreadable: reminder after the grace window" 'printf "%s" "$OUT" | grep -q "Context was compacted"'
OUT=$(stop_hook "$P" "$X")
check "unreadable: then the Stop block fires" 'printf "%s" "$OUT" | jq -e ".decision == \"block\"" >/dev/null 2>&1'

# --- 3. Compact Instructions section in the protocol -------------------------
BLOCK=$(sed -n '/<!-- megavibe-v3 -->/,/<!-- \/megavibe-v3 -->/p' "$REPO/template/CLAUDE.md")
check "protocol: has a Compact Instructions heading inside the markers" 'printf "%s\n" "$BLOCK" | grep -qE "^#+ Compact Instructions$"'
SECTION=$(printf '%s\n' "$BLOCK" | awk '/^#+ Compact Instructions$/{f=1;next} f&&/^#+ /{exit} f')
check "protocol: Compact Instructions is short (index rule)" '[ "$(printf "%s\n" "$SECTION" | grep -c .)" -le 8 ]'

printf 'compaction-channels: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
