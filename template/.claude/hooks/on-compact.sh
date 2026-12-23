#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures.
# jq or file operations can fail on edge cases; the hook must still emit output.
_hook_error() {
  local msg="on-compact.sh failed at line $1: $2"
  echo "$msg" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  jq -n --arg msg "$msg" '{systemMessage: $msg}' 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — auto re-hydrate context after compaction
# Triggered by: SessionStart (matcher: "compact")
# Only acts when source === "compact". SessionStart:compact runs after both an
# automatic and a manual /compact (confirmed in a real transcript under Claude
# Code 2.1.337, which overturned an earlier note that a manual /compact might
# not run it). It is the only hook that sets the rehydration flag.
#
# Strategy (since 2026-10-11 nothing large is injected; see the end of the script):
# - Write the orientation to .agent/LOGS/rehydration-instructions.<sid>.md:
#   DECISIONS.md + TASKS.md + LESSONS.md + git state + the old WORKING_CONTEXT,
#   and the raw FULL_CONTEXT.md when it is under 10KB
# - Emit a short additionalContext: run /rehydrate (reviewers.sh digest-chain:
#   codex-review.sh → Claude subagent, or without Codex gemini-review.sh (capped)
#   → Claude subagent), or read a WORKING_CONTEXT newer than the durable state
#
# Improvements over v1:
# - LESSONS.md included (was missing)
# - Raw FULL_CONTEXT for small files (was never included)
# - No-cliff rule: backend output >= input size or 400 lines, whichever smaller
# - Source-of-truth guard: always compact from raw FULL_CONTEXT.md, not old WC
# - poma-memory search suggestion for targeted context augmentation
#
# CRITICAL: the backend must always read raw .agent/FULL_CONTEXT.md from disk
# (the append-only source of truth), NEVER from a previous WORKING_CONTEXT.md.
#
# Session isolation: rehydration flag and WORKING_CONTEXT are session-scoped.

# Only act if this is a Megavibe-initialized project with jq (both checked
# before the redirect below, which would otherwise touch files outside one)
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

# Redirect stderr to debug log (avoids confusing Claude Code's hook capture)
mkdir -p ".agent/LOGS" 2>/dev/null || true
if { exec 3>".agent/LOGS/on-compact-debug.log"; } 2>/dev/null; then
  exec 2>&3 3>&-
else
  exec 2>/dev/null
fi

# Require jq
command -v jq &>/dev/null || exit 0

mkdir -p ".agent/LOGS"

INPUT=$(cat)
SOURCE=$(echo "$INPUT" | jq -r '.source // ""')

# Only act on compaction events
[ "$SOURCE" = "compact" ] || exit 0

echo "on-compact.sh fired at $(date -u +%Y-%m-%dT%H:%M:%SZ)" >&2

# A subagent's compaction is not this session's: same guard as on-pre-compact.sh
# (subagents share the parent's session_id; the docs do not say whether this
# event fires for them, so both documented-adjacent signals are checked).
_OC_AGENT=$(echo "$INPUT" | jq -r '.agent_id // ""' 2>/dev/null || echo "")
_OC_SIDF=$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null || echo "")
[ -n "$_OC_SIDF" ] && case "$(echo "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)" in */"$_OC_SIDF"/subagents/agent-*.jsonl) _OC_AGENT="${_OC_AGENT:-subagent-path}" ;; esac
if [ -n "$_OC_AGENT" ]; then echo "subagent compaction (${_OC_AGENT}): nothing to do" >&2; exit 0; fi

# Extract session ID for scoping
SID=$(echo "$INPUT" | jq -r '.session_id // "default"' | cut -c1-12)
# Same gate as SID_FULL. `cut` bounds the LENGTH but not the content: a
# session_id of "../../../../" survives it intact, and this value is a path
# component in the flag filenames below.
case "$SID" in
  ''|.|..|*[!A-Za-z0-9._-]*) SID="default" ;;
esac
# The sessions DIRECTORY is keyed on the FULL session id, not the 12-char SID
# used for flat flag files. /rehydrate derives its path from session_id in the
# hook payload, so truncating here made the hook advertise one directory while
# the skill wrote another: the stale-context hint read an empty file, and
# .needs-rehydration never cleared because the file it watches was never the
# file that got written.
SID_FULL=$(echo "$INPUT" | jq -r '.session_id // "default"')
SID_FULL="${SID_FULL:-default}"
# Validate before it becomes a path component. session_id comes from the harness
# and is a UUID in practice, but this string is interpolated into mkdir/read
# targets, and "in practice" is not a boundary. Anything outside a safe charset
# — or a bare . / .. — falls back to the same "default" the missing-id case uses.
case "$SID_FULL" in
  ''|.|..|*[!A-Za-z0-9._-]*) SID_FULL="default" ;;
esac
SESSION_DIR=".agent/sessions/${SID_FULL}"
mkdir -p "$SESSION_DIR" 2>/dev/null || true

# Reset augment-search ledgers: compaction drops the just-written / already-seen
# content out of the live window, so re-injecting it becomes useful again. Without
# this reset, post-compaction recall would stay silent on exactly the context the
# summary just shed. (See augment-search.sh / reindex-agent.sh.)
rm -f ".agent/LOGS/injected.${SID}.log" ".agent/LOGS/session-writes.${SID}.log" 2>/dev/null || true

# Re-arm the compaction autopilot. Its flags are per-SESSION but the thing they
# describe is per-FILL-CYCLE: after a compaction the window is nearly empty and
# will fill again, so a .closeout-done left over from the previous cycle would
# silence the hook for the rest of the session — the exact failure it exists to
# prevent, reintroduced by its own success. Cleared here because this is the one
# hook that runs at the cycle boundary.
# Order matters for the rehydrate reminder: a Stop can run while this hook
# does. First the old nag count goes and the grace window starts (so no
# reminder re-creates the count), then the spent Stop-block marker goes, and
# the new flag is published last (below). The other way round, a Stop between
# the steps saw an old flag, an old count and no block marker, and spent the
# new compaction's one block before its first reminder.
rm -f ".agent/LOGS/.rehydrate-nagcount.${SID}" 2>/dev/null || true
date +%s > ".agent/LOGS/.compact-ts.${SID}" 2>/dev/null || true
rm -f ".agent/LOGS/.closeout-done.${SID}"       ".agent/LOGS/.closeout-blocked.${SID}"       ".agent/LOGS/.closeout-count.${SID}"       ".agent/LOGS/.rehydrate-nudge.${SID}"       ".agent/LOGS/.rehydrate-blocked.${SID}" 2>/dev/null || true

WC_PATH="${SESSION_DIR}/WORKING_CONTEXT.md"
# Read-side migration. A session already running when this fix landed has its
# context in the old truncated directory, and compaction is exactly the moment
# that file is worth the most. Reads fall back to it; WC_PATH — the path
# advertised to Claude as the write target — stays canonical, so the next
# /rehydrate moves the session forward instead of deepening the split.
WC_READ="$WC_PATH"
[ -s "$WC_READ" ] || [ ! -s ".agent/sessions/${SID}/WORKING_CONTEXT.md" ] \
  || WC_READ=".agent/sessions/${SID}/WORKING_CONTEXT.md"
INSTRUCTIONS_FILE=".agent/LOGS/rehydration-instructions.${SID}.md"

# --- Ledger (opt-in; see ledger-path.sh): LEDGER_DIR stays empty without one ---
LEDGER_DIR=""; _LH="${0%/*}/ledger-path.sh"; [ -f "$_LH" ] || _LH="${HOME:-/nonexistent}/.megavibe/template/.claude/hooks/ledger-path.sh"
[ -f "$_LH" ] && . "$_LH" && ledger_find

# WC freshness gate: /rehydrate rebuilds WORKING_CONTEXT from the events,
# snapshot.md, DECISIONS.md and TASKS.md. When the existing one is newer than
# all of them, a rehydration would rebuild it from the same state, so reading
# it is enough and no reminder is armed (the user can still run /rehydrate).
# It is stale when any of those inputs was written after it, and missing when
# absent or empty (-s: /rehydrate's own failure path leaves an EMPTY file).
# Keep wc_state identical to the copy in on-pre-compact.sh.
wc_state() { # wc_state FILE: sets WC_STATE fresh|stale|missing, WC_NEWER, WC_REG
  WC_STATE=missing; WC_NEWER=0; WC_REG=0
  { [ -f "$1" ] && [ -s "$1" ]; } || return 0
  WC_NEWER=$(find .agent/events -type f ! -name '.*' -newer "$1" 2>/dev/null | wc -l | tr -d ' ')
  case "$WC_NEWER" in ''|*[!0-9]*) WC_NEWER=0 ;; esac
  # An old project without an event log appends to FULL_CONTEXT.md directly.
  _wl=".agent/snapshot.md .agent/DECISIONS.md .agent/TASKS.md"
  [ -d .agent/events ] || _wl="$_wl .agent/FULL_CONTEXT.md"
  for _wf in $_wl; do
    if [ "$_wf" -nt "$1" ]; then WC_REG=$((WC_REG + 1)); fi
  done
  if [ -n "$LEDGER_DIR" ] && ledger_newer "$1"; then WC_REG=$((WC_REG + 1)); fi
  if [ $((WC_NEWER + WC_REG)) -eq 0 ]; then WC_STATE=fresh; else WC_STATE=stale; fi
}
wc_state "$WC_READ"
WC_FRESH=0; [ "$WC_STATE" = fresh ] && WC_FRESH=1
case "$WC_STATE" in
  fresh) WC_WHY="Your WORKING_CONTEXT (${WC_READ}) is newer than every event and register in .agent/" ;;
  stale) WC_WHY="Your WORKING_CONTEXT is stale: ${WC_NEWER} event(s) and ${WC_REG} register file(s) were written after it" ;;
  *)     WC_WHY="This session has no working context yet" ;;
esac

FULL_CONTEXT_SIZE=$(wc -c < .agent/FULL_CONTEXT.md 2>/dev/null || echo "0")
FULL_CONTEXT_SIZE=$(echo "$FULL_CONTEXT_SIZE" | tr -d ' ')
FULL_CONTEXT_LINES=$(wc -l < .agent/FULL_CONTEXT.md 2>/dev/null || echo "0")
FULL_CONTEXT_LINES=$(echo "$FULL_CONTEXT_LINES" | tr -d ' ')
case "$FULL_CONTEXT_SIZE" in ''|*[!0-9]*) FULL_CONTEXT_SIZE=0 ;; esac
case "$FULL_CONTEXT_LINES" in ''|*[!0-9]*) FULL_CONTEXT_LINES=0 ;; esac

# --- Rehydration flag: one policy for every size ---
# Published here, BEFORE the orientation below is built: this hook is the only
# writer of the flag, so an unrelated read error while building the orientation
# (an unreadable DECISIONS.md, a git failure) must not end the hook through the
# error trap before the flag exists. It comes after the ordered resets above
# (nag count and grace window, then the spent Stop-block marker).
# Pending unless the WORKING_CONTEXT is fresh (newer than every event and
# register; then /rehydrate is optional and nothing reminds). An empty .agent/ always needs the
# recording steps, so the bootstrap case never counts as fresh.
if [ "$FULL_CONTEXT_LINES" -gt 10 ] && [ "$WC_FRESH" -eq 1 ]; then
  rm -f ".agent/LOGS/.needs-rehydration.${SID}" 2>/dev/null || true
else
  echo 0 > ".agent/LOGS/.needs-rehydration.${SID}" 2>/dev/null || true
fi

# --- Read structured files (capped by bytes; they go into the orientation file
# below, which Claude reads on demand — NOT into the hook output, see the end
# of this script). DECISIONS
# in particular grows unbounded — at ~140KB it crowds out git state, tasks,
# and lessons entirely. Cap each section by BYTES (line-based tail is
# unbounded when individual lines are long, as they are in DECISIONS tables).
# Emit a pointer so Claude can Read the full file on demand.
_cap_inline() {
  local path="$1" max_bytes="$2"
  if [ ! -f "$path" ]; then
    echo "(empty)"
    return
  fi
  local size
  size=$(wc -c < "$path" 2>/dev/null | tr -d ' ')
  size="${size:-0}"
  if [ "$size" -le "$max_bytes" ] 2>/dev/null; then
    cat "$path"
    return
  fi
  local total_lines
  total_lines=$(wc -l < "$path" 2>/dev/null | tr -d ' ')
  printf '...[truncated — showing last %s of %s bytes (%s lines total). Read %s for full content; the first line below may be partial.]...\n\n' \
    "$max_bytes" "$size" "$total_lines" "$path"
  tail -c "$max_bytes" "$path"
}
# Best-effort: an unreadable register leaves a placeholder, never the error trap.
DECISIONS=$(_cap_inline .agent/DECISIONS.md 8192 2>/dev/null) || DECISIONS="(unreadable: .agent/DECISIONS.md)"
TASKS=$(_cap_inline .agent/TASKS.md 6144 2>/dev/null) || TASKS="(unreadable: .agent/TASKS.md)"
LESSONS=$(_cap_inline .agent/LESSONS.md 6144 2>/dev/null) || LESSONS="(unreadable: .agent/LESSONS.md)"

# --- Inline /catchup: git state + pre-compact WORKING_CONTEXT (if any) ---
# Folding catchup into the hook means post-compact Claude only has to run
# one slash command (/rehydrate). The catchup skill is still available for
# session-start orientation.
GIT_BRANCH=$(git branch --show-current 2>/dev/null || echo "(unknown)")
GIT_LOG=$(git log --oneline -10 2>/dev/null || echo "(no commits)")
GIT_DIFF_STAT=$(git diff --stat 2>/dev/null || echo "")
[ -z "$GIT_DIFF_STAT" ] && GIT_DIFF_STAT="(clean — no uncommitted changes)"

GIT_STATE="--- Git state ---
Branch: ${GIT_BRANCH}
Recent commits:
${GIT_LOG}
Uncommitted changes:
${GIT_DIFF_STAT}"

# With a ledger, name it as the task and decision record next to the git state,
# and in the recording steps of an empty .agent/.
REG_STEPS="2. Update .agent/DECISIONS.md with any decisions from the summary.
3. Update .agent/TASKS.md with pending tasks from the summary."
REG_SHORT="2. Update .agent/DECISIONS.md and .agent/TASKS.md from it."
if [ -n "$LEDGER_DIR" ]; then
  GIT_STATE="${GIT_STATE}

--- Ledger ---
${LEDGER_DIR} is this project's record of tasks and decisions: run \`megavibe ledger list\`, or
read the <id>.json files whose state is not done or dropped. TASKS.md below is secondary."
  REG_STEPS="2. Record any decisions from the summary in the ledger at ${LEDGER_DIR}.
3. Record pending tasks from the summary there too."
  REG_SHORT="2. Record its decisions and open tasks in the ledger at ${LEDGER_DIR}."
fi

# Pre-compact WORKING_CONTEXT may still exist from before /compact fired.
# It's stale (compaction summary is now the source of truth) but useful as
# a what-was-I-doing hint. Truncate to 40 lines — even at 40 lines this is
# a stale hint, not authoritative; it goes into the orientation file.
OLD_WC=""
if [ -f "$WC_READ" ]; then
  OLD_WC_BODY=$(head -40 "$WC_READ" 2>/dev/null || echo "")
  if [ -n "$OLD_WC_BODY" ]; then
    OLD_WC="--- Pre-compact WORKING_CONTEXT.md (first 40 lines, stale hint only) ---
${OLD_WC_BODY}"
  fi
fi

# --- Check FULL_CONTEXT.md size ---

echo "FULL_CONTEXT: ${FULL_CONTEXT_SIZE} bytes, ${FULL_CONTEXT_LINES} lines" >&2

# --- Build additionalContext based on size ---

# One freshness-dependent instruction, used by every strategy below and by the
# short message, so the orientation file never contradicts it.
if [ "$WC_FRESH" -eq 1 ]; then
  REHYDRATE_HINT="${WC_WHY}, so a rehydration would rebuild it from
the same state. Treat it as your source of truth — running
/rehydrate now is OPTIONAL. If you decide carryover context is enough,
just continue working; the hooks will not remind you."
else
  REHYDRATE_HINT="${WC_WHY}. Run /rehydrate — it regenerates ${WC_PATH} via the digest backend chain
(reviewers.sh digest-chain; full AI-powered recovery). Do /rehydrate BEFORE resuming any other
work. Until it completes, stale-context nags are suppressed for ~5 minutes
so you get a clean window."
fi

if [ "$FULL_CONTEXT_LINES" -le 10 ]; then
  # === BOOTSTRAP: .agent/ files are empty ===
  echo "Strategy: bootstrap (empty .agent/ files)" >&2

  CONTEXT="⚠️ CONTEXT WAS JUST COMPACTED — .agent/ FILES ARE EMPTY

Session: ${SID_FULL}
WORKING_CONTEXT path: ${WC_PATH}

The .agent/ context files were never populated during this session. The
compaction summary above is your ONLY source of context. Before continuing:

1. IMMEDIATELY record a summary of the compaction above with
   \`.claude/hooks/agent-log.sh append\` (entry text on stdin; never edit
   FULL_CONTEXT.md, it is rendered). Include: goal, key decisions, files
   changed, current state, what was being worked on.
${REG_STEPS}
4. Then run /rehydrate — this is your only required slash command. It will
   regenerate ${WC_PATH} via Codex (full AI-powered recovery).

DO NOT skip steps 1–3. The compaction summary will be lost if you don't
externalize it now. Orientation (git state + /catchup equivalent) is inlined
below so you do NOT need to run /catchup separately.

${GIT_STATE}

--- DECISIONS.md ---
${DECISIONS}

--- TASKS.md ---
${TASKS}

--- LESSONS.md ---
${LESSONS}"

elif [ "$FULL_CONTEXT_SIZE" -lt 10240 ]; then
  # === SMALL: the orientation file carries the whole FULL_CONTEXT ===
  echo "Strategy: small log included in the orientation file (${FULL_CONTEXT_SIZE} bytes < 10KB)" >&2
  FULL_CONTEXT=$(cat .agent/FULL_CONTEXT.md 2>/dev/null || echo "")

  CONTEXT="✅ CONTEXT WAS COMPACTED — orientation below.

Session: ${SID_FULL}
WORKING_CONTEXT path: ${WC_PATH}
FULL_CONTEXT on disk: .agent/FULL_CONTEXT.md (${FULL_CONTEXT_LINES} lines, ${FULL_CONTEXT_SIZE} bytes — small enough to include below)

## Post-compact recovery

${REHYDRATE_HINT}

The catchup-equivalent (git state + .agent/ files) is included below, so
/catchup is not needed.

${GIT_STATE}

--- DECISIONS.md ---
${DECISIONS}

--- TASKS.md ---
${TASKS}

--- LESSONS.md ---
${LESSONS}

${OLD_WC}

--- FULL_CONTEXT.md (raw) ---
${FULL_CONTEXT}"

else
  # === NORMAL: instruct Claude to call the backend chain for a focused summary ===
  echo "Strategy: rehydration instructions (${FULL_CONTEXT_SIZE} bytes, ${FULL_CONTEXT_LINES} lines, wc_fresh=${WC_FRESH})" >&2


  CONTEXT="⚠️ CONTEXT WAS JUST COMPACTED

Session: ${SID_FULL}
WORKING_CONTEXT path: ${WC_PATH}
FULL_CONTEXT on disk: .agent/FULL_CONTEXT.md (${FULL_CONTEXT_LINES} lines, ${FULL_CONTEXT_SIZE} bytes — the append-only source of truth, too large to inline)
Durable backup of these instructions: ${INSTRUCTIONS_FILE}

## Post-compact recovery

${REHYDRATE_HINT}

Orientation (git state + structured .agent/ files) is included below so
/catchup is not needed separately.

${GIT_STATE}

--- DECISIONS.md ---
${DECISIONS}

--- TASKS.md ---
${TASKS}

--- LESSONS.md ---
${LESSONS}

${OLD_WC}"
fi

# --- Record cooldown for proactive compaction ---
# log-tool-event.sh checks this timestamp to suppress nudges post-compaction
date +%s > ".agent/LOGS/.compact-ts.${SID}" 2>/dev/null || true

# --- Write the full orientation to a file ---
# This file, not the hook output, carries the orientation. Measured on 20 real
# compactions (2026-10-01..10): the full text was 19-28 KB, and Claude Code saved
# every one of them to disk and showed the model a 2 KB preview, so DECISIONS,
# TASKS, LESSONS and the old WORKING_CONTEXT never reached it. The output below
# stays small enough to be delivered whole and points here.
cat > "$INSTRUCTIONS_FILE" << INSTREOF
$CONTEXT
INSTREOF
echo "Wrote rehydration instructions to ${INSTRUCTIONS_FILE}" >&2

if [ "$FULL_CONTEXT_LINES" -le 10 ]; then
  SHORT="CONTEXT WAS JUST COMPACTED, and .agent/ is nearly empty: the compaction summary is your only record of this session. Before anything else:
1. Record the summary's essentials (goal, decisions, files changed, current state) with \`.claude/hooks/agent-log.sh append\` (text on stdin).
${REG_SHORT}
3. Run /rehydrate (it writes ${WC_PATH})."
elif [ "$WC_FRESH" -eq 1 ]; then
  # WC_READ, not WC_PATH: a session from before the full-id fix keeps its WC in
  # the 12-character directory, and that is the file that was found fresh.
  SHORT="CONTEXT WAS JUST COMPACTED. ${WC_WHY}: Read it in full and continue. /rehydrate is optional (it writes ${WC_PATH})."
else
  SHORT="CONTEXT WAS JUST COMPACTED. ${WC_WHY}. Run /rehydrate before any other work: it rebuilds ${WC_PATH} from .agent/ and git. Then Read that file in full."
fi
# No branch name or commit subjects here: they are text a cloned repo controls,
# and this channel is read as instructions. They are in the orientation file.
SHORT="${SHORT}
Recover without asking the user, then continue working. Mention compaction only if the user asks, or once if the session settings have auto-compaction disabled.

Session: ${SID_FULL}

Full orientation (git state, DECISIONS, TASKS, LESSONS, the pre-compact WORKING_CONTEXT): Read ${INSTRUCTIONS_FILE}. Use it if /rehydrate cannot run; /catchup is not needed."
[ -z "$LEDGER_DIR" ] || SHORT="${SHORT}
Ledger (this project's tasks and decisions): ${LEDGER_DIR}"
# The register-currency warning on-pre-compact.sh found, if any: the one part of
# its report that can contradict the records the model is about to trust.
REG_WARN_FILE=".agent/LOGS/.reg-warn.${SID}"
if [ -s "$REG_WARN_FILE" ]; then
  # Only lines of the one format on-pre-compact.sh writes are carried; a stale or
  # clone-supplied cache file cannot add other text to the message.
  _RW=$(head -c 2000 "$REG_WARN_FILE" 2>/dev/null | grep -E '^- TASKS\.md §0 carries the date [0-9]{4}-[0-9]{2}-[0-9]{2} — [0-9]{1,5} days ago\. Confirm it still describes the repo before repeating it\.$' | head -n 5 || true)
  if [ -n "$_RW" ]; then
    SHORT="${SHORT}

REGISTER CURRENCY: the records may describe a state the repo has left:
${_RW}
Re-read TASKS §0 against git before repeating it as current."
  fi
fi
# The deliverables register on-pre-compact.sh found (open asks without a file).
# Only five validated integers are read from the cache file and the text is rendered
# here: a stale or clone-supplied file cannot put any other text into the message.
ASK_COUNTS_FILE=".agent/LOGS/.ask-counts.${SID}"
if [ -s "$ASK_COUNTS_FILE" ]; then
  _ac=$(head -c 64 "$ASK_COUNTS_FILE" 2>/dev/null | head -n 1 || true)
  if printf '%s' "$_ac" | grep -qE '^[0-9]{1,7} [0-9]{1,7} [0-9]{1,7} [0-9]{1,7} [0-9]{1,7}$'; then
    IFS=' ' read -r _ao _an _ar _ab _at5 <<ASK_EOF
$_ac
ASK_EOF
    _at=""
    [ "$_ao" -eq 0 ] || _at="${_at} ${_ao} ask(s) still open;"
    [ "$_an" -eq 0 ] || _at="${_at} ${_an} ask(s) marked done whose file is not in megavibe-deliverables/;"
    [ "$_ar" -eq 0 ] || _at="${_at} ${_ar} research note(s) in .agent/RESEARCH newer than the newest deliverable (heuristic);"
    [ "$_ab" -le 4000 ] || _at="${_at} the STATUS.md Now section is ${_ab} bytes (cap about 4000);"
    [ "$_at5" -eq 0 ] || _at="${_at} STATUS.md is over 512 KB so the counts cover only its first 512 KB;"
    if [ -n "$_at" ]; then
      SHORT="${SHORT}

DELIVERABLES REGISTER (counts only, no file content):${_at} read the Asked for table in megavibe-deliverables/STATUS.md and finish or update the rows."
    fi
  fi
fi
# Hard bound: a line that grows past it would put us back behind the preview.
[ "${#SHORT}" -le 3000 ] || SHORT="${SHORT:0:2990}
[...]"

echo "Emitting additionalContext (${#SHORT} chars; full orientation ${#CONTEXT} chars in file)" >&2

# Recovery is automatic; only the model needs these instructions.
jq -n --arg ctx "$SHORT" \
  '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
