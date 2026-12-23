#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures,
# especially during parallel tool calls where multiple instances race.
# Capture and report errors instead of crashing with unhelpful "hook error".
_hook_error() {
  local msg="log-tool-event.sh failed at line $1: $2"
  echo "$msg" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  jq -n --arg msg "$msg" '{systemMessage: $msg}' 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — log every tool event to .agent/LOGS/tool-events.jsonl
# Also: nudge Claude if .agent/ context files haven't been updated recently,
# nag if post-compaction re-hydration hasn't happened yet,
# and keep durable state current when context exceeds token thresholds.
#
# Triggered by: PostToolUse (all tools), PostToolUseFailure (Bash)
# Input: hook stdin JSON (tool_name, tool_input, tool_response, etc.)
#
# Session isolation: counter, rehydration flag, and tool-events log are
# scoped per session_id to prevent races between concurrent sessions.
#
# Concurrency safety: flock is used for atomic counter operations.
# JSONL logging is best-effort — failures must not block the nudge path.
#
# ⚠️ MORATORIUM (self-audit 2026-04-20): this hook already carries six
# independent concerns (logging, staleness counter, three compact tiers,
# rehydrate nag, update-applied alert, task-progress events) across ~280
# lines. It fires on every tool call. Any seventh concern goes in its own
# hook file — do not pile further into this one.

# Only run if this is a Megavibe-initialized project
[ -d ".agent" ] || exit 0

# Require jq — exit silently if missing (don't block Claude)
command -v jq &>/dev/null || exit 0

LOGDIR=".agent/LOGS"
NUDGE_THRESHOLD=8
NUDGE_REPEAT=20
# Tiered proactive-compaction nudges (escalating urgency). Tier values are
# computed at runtime as 50% / 75% / 90% of the point where this session
# auto-compacts (compact-window.sh: the window in force, capped at the model's
# context, less 33K). This keeps every tier BEFORE the harness compacts,
# whatever the model size or the window the user or Claude Code chose.
# Each tier fires AT MOST once per session until a higher tier is crossed;
# the tier counter resets after an actual compaction event.
TOKEN_COOLDOWN_SECS=300

mkdir -p "$LOGDIR" 2>/dev/null || true

# Read stdin, extract session ID for scoping
INPUT=$(cat)
SID=$(echo "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null | cut -c1-12)
SID="${SID:-default}"
# The sessions DIRECTORY is keyed on the FULL session id, not the 12-char SID
# used for flat flag files. /rehydrate derives its path from session_id in the
# hook payload, so truncating here made the hook advertise one directory while
# the skill wrote another: the stale-context hint read an empty file, and
# .needs-rehydration never cleared because the file it watches was never the
# file that got written.
SID_FULL=$(echo "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null)
SID_FULL="${SID_FULL:-default}"
# Validate before it becomes a path component. session_id comes from the harness
# and is a UUID in practice, but this string is interpolated into mkdir/read
# targets, and "in practice" is not a boundary. Anything outside a safe charset
# — or a bare . / .. — falls back to the same "default" the missing-id case uses.
case "$SID_FULL" in
  ''|.|..|*[!A-Za-z0-9._-]*) SID_FULL="default" ;;
esac

# A subagent's tool calls carry the parent's session_id plus an agent_id. Every
# nudge below is for the MAIN thread: a subagent call must not consume a
# one-shot nudge (tier, 8-call threshold) or count toward the rehydrate
# reminders, and must not receive them either.
_TE_AGENT=$(printf '%s' "$INPUT" | jq -r '.agent_id // ""' 2>/dev/null || echo "")
# A subagent's payload can carry the parent's session_id and no agent_id; its
# transcript path tells (the guard on-compact.sh and disk-check.sh use).
[ -n "$SID_FULL" ] && case "$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)" in */"$SID_FULL"/subagents/agent-*.jsonl) _TE_AGENT="${_TE_AGENT:-subagent-path}" ;; esac

# Session-scoped paths (prevent concurrent session races)
LOGFILE="${LOGDIR}/tool-events.${SID}.jsonl"
COUNTER_FILE="${LOGDIR}/.tool-call-counter.${SID}"
REHYDRATE_FLAG="${LOGDIR}/.needs-rehydration.${SID}"

# --- Best-effort JSONL logging (must NOT abort the nudge path) ---
# Piped through redact-secrets.sh: this file records tool inputs and responses
# verbatim, so `env`, `printenv` or a curl echoing its headers would otherwise
# write live credentials to disk permanently. Falls through to a direct write if
# the redactor is missing, so logging never depends on it.
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "unknown")
REDACTOR="$(dirname "$0")/redact-secrets.sh"
if [ -x "$REDACTOR" ]; then
  # Buffer the one JSONL line rather than piping straight to the file: if the
  # redactor emits nothing (a broken helper exits before printing, which its own
  # in-process fallback cannot catch), the line would vanish silently. It is a
  # single line of jq output — no NULs, no trailing-newline subtleties — so a
  # command substitution is safe here in a way it is not for arbitrary payloads.
  RAW_LINE=$(echo "$INPUT" | jq -c --arg ts "$TIMESTAMP" '. + {logged_at: $ts}' 2>/dev/null)
  RED_LINE=$(printf '%s' "$RAW_LINE" | "$REDACTOR" 2>/dev/null)
  if [ -n "$RED_LINE" ]; then
    printf '%s\n' "$RED_LINE" >> "$LOGFILE" 2>/dev/null || true
  elif [ -n "$RAW_LINE" ]; then
    # Redactor produced nothing: keep the log line, and say the control is off.
    if [ ! -f "${LOGDIR}/.redaction-off.${SID}" ]; then
      : > "${LOGDIR}/.redaction-off.${SID}" 2>/dev/null
      echo "$(date -u +%FT%TZ) log-tool-event.sh: ${REDACTOR} produced no output — log redaction is OFF" \
        >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
    fi
    printf '%s\n' "$RAW_LINE" >> "$LOGFILE" 2>/dev/null || true
  fi
else
  # No redactor next to $0: the log still gets written, but unfiltered. A
  # disabled control must not look like a working one.
  if [ ! -f "${LOGDIR}/.redaction-off.${SID}" ]; then
    : > "${LOGDIR}/.redaction-off.${SID}" 2>/dev/null
    echo "$(date -u +%FT%TZ) log-tool-event.sh: redact-secrets.sh not found at ${REDACTOR} — log redaction is OFF" \
      >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  fi
  echo "$INPUT" | jq -c --arg ts "$TIMESTAMP" '. + {logged_at: $ts}' >> "$LOGFILE" 2>/dev/null || true
fi

# --- Cross-tool rehydrate-flag clear (defense in depth) ---
# The Edit/Write branch below clears the flag when Claude writes the canonical
# WORKING_CONTEXT via the Write tool. But /rehydrate's curl fallback redirects
# jq output into the file (Bash), which produces no Write event. Generic fix:
# if the canonical file exists and is newer than the flag, rehydration
# happened — clear regardless of which tool wrote it. Two stats per call.
# Both spellings are checked: the full id is canonical, the 12-char one is what
# a session that started before this fix wrote. The truncated path is NOT
# strictly this session's — any session sharing the first 12 characters maps to
# it, and so does the shared flag file itself. That collision predates this hook
# and is negligible for UUIDs; it is recorded here rather than implied away,
# because the previous wording claimed a scoping guarantee that does not exist.
# What this loop does prove is mtime, not authorship: a fresh WORKING_CONTEXT is
# inferred from "newer than the flag", so an unrelated touch also satisfies it.
# The cost of that false positive is one skipped nudge, which is why it stands.
for _wc in ".agent/sessions/${SID_FULL}/WORKING_CONTEXT.md" ".agent/sessions/${SID}/WORKING_CONTEXT.md"; do
  [ -f "$REHYDRATE_FLAG" ] || break
  # NOT `$_wc -nt $FLAG`: -nt is whole-second on the bash 3.2 macOS ships, so a
  # rehydrate landing in the same second as the flag compared as older. That is
  # the common case — the flag is set at compaction and /rehydrate runs moments
  # later — and it produced three false nags then a false auto-clear, plus the
  # forced Stop turn this whole change exists to remove. Equality means fresh:
  # on-compact.sh only sets the flag when the WC is missing or older than an
  # event or register, so an existing WC predates the flag by the time those
  # writes took; a WC written in the compaction's own second counts as fresh.
  if [ -f "$_wc" ] && [ -s "$_wc" ] && [ ! "$REHYDRATE_FLAG" -nt "$_wc" ]; then
    rm -f "$REHYDRATE_FLAG" 2>/dev/null || true
  fi
done

# --- Ledger (opt-in; see ledger-path.sh): LEDGER_DIR stays empty without one ---
LEDGER_DIR=""; _LH="${0%/*}/ledger-path.sh"; [ -f "$_LH" ] || _LH="${HOME:-/nonexistent}/.megavibe/template/.claude/hooks/ledger-path.sh"
[ -f "$_LH" ] && . "$_LH" && ledger_find

# --- Generic mtime-based reset ---
# Catches writes to .agent/*.md by any tool, not just Edit/Write. Bash
# heredocs (`cat >> .agent/FULL_CONTEXT.md <<EOF`), `tee -a`, multi-line
# scripts, and any other write path leave the file's mtime newer than the
# counter file. Treat that as "context just got flushed". Excludes
# .agent/LOGS/ so the hook's own JSONL writes don't reset the counter.
# An item file of the ledger counts the same way.
MTIME_RESET=0
if [ -f "$COUNTER_FILE" ]; then
  NEWEST_AGENT_MD=$(find .agent -name '*.md' -not -path '.agent/LOGS/*' -newer "$COUNTER_FILE" -print -quit 2>/dev/null) || true   # the counter can vanish between the test and find (another session's reset): exit 1 is no error here
  if [ -z "$NEWEST_AGENT_MD" ] && [ -n "$LEDGER_DIR" ] && ledger_newer "$COUNTER_FILE"; then NEWEST_AGENT_MD=ledger; fi
  if [ -n "$NEWEST_AGENT_MD" ]; then
    MTIME_RESET=1
    (
      flock -x 200 2>/dev/null
      echo "0" > "$COUNTER_FILE"
    ) 200>"${COUNTER_FILE}.lock" 2>/dev/null || echo "0" > "$COUNTER_FILE" 2>/dev/null || true
  fi
fi

# --- Mid-session disk check, part 1: is a check due? ------------------------
# disk-check.sh runs at SessionStart only; a long session fills the disk in
# between (2026-11-03: 14.8 GB of reviewer copies, venvs and model downloads in
# one session's scratchpad, 8 GB left, noticed by the user). A check is due
# when this session's stamp (.disk-stamp.<sid>) is missing or older than
# MEGAVIBE_DISK_CHECK_MINS minutes (default 5, 0 off): a time stamp needs no
# counter and no lock on the hot path (a per-call counter went through four
# review rounds of lost increments and lock races). The check itself holds a
# kernel lock (perl flock), so a crashed owner releases it and nothing is ever
# reclaimed by hand. The check itself is part 2,
# further down; a call that returns before it (a context write) simply leaves
# the stamp alone, so the next call checks. Subagent calls never check.
DISK_MINS="${MEGAVIBE_DISK_CHECK_MINS:-5}"
case "$DISK_MINS" in
  ''|*[!0-9]*) DISK_MINS=5 ;;
  *) DISK_MINS="${DISK_MINS#"${DISK_MINS%%[!0]*}"}"; DISK_MINS="${DISK_MINS:-0}"
     [ "${#DISK_MINS}" -gt 4 ] && DISK_MINS=5 ;;
esac
DISK_SCRIPT="${HOME:-}/.megavibe/scripts/disk-watch.sh"
DISK_LEVEL_FILE="${LOGDIR}/.disk-level.${SID}"
DISK_STAMP_FILE="${LOGDIR}/.disk-stamp.${SID}"
DISK_LOCK_FILE="${LOGDIR}/.disk-lock.${SID}"
DISK_HELPER="$(dirname "$0")/disk-midsession.sh"
_disk_age() {  # seconds since the file's mtime; empty (and status 1) when unknown
  # Two separate attempts: on GNU, `stat -f %m` prints filesystem info and
  # fails on %m, so an `a || b` chain would glue both outputs together.
  local m
  m=$(stat -f %m "$1" 2>/dev/null) || m=$(stat -c %Y "$1" 2>/dev/null) || return 1
  case "$m" in ''|*[!0-9]*) return 1 ;; esac
  echo $(( $(date +%s) - m ))
}
_disk_due() {  # status 0 when the stamp is missing or old enough
  local age; age=$(_disk_age "$DISK_STAMP_FILE") || return 0
  [ "$age" -ge $((DISK_MINS * 60)) ]
}
DISK_CHECK_NOW=0
# perl supplies both the kernel lock (flock) and the deadline (alarm); without
# it there is no bounded way to run the check, so it is skipped (macOS and
# every common Linux ship perl).
if [ "$DISK_MINS" -gt 0 ] && [ "${MEGAVIBE_DISK_WATCH:-1}" != "0" ] && [ -z "$_TE_AGENT" ] \
   && [ -x "$DISK_SCRIPT" ] && [ -f "$DISK_HELPER" ] && command -v perl >/dev/null 2>&1 && _disk_due; then
  DISK_CHECK_NOW=1
fi

# --- Context freshness nudge (the CRITICAL path) ---
# Check if this tool call was itself a write to .agent/*.md (reset counter if so)
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null || echo "")
FILE_PATH=$(echo "$INPUT" | jq -r '.tool_input.file_path // ""' 2>/dev/null || echo "")

if [[ "$TOOL_NAME" =~ ^(Edit|Write)$ ]] && [[ "$FILE_PATH" == *".agent/"*".md" ]]; then
  # Claude just wrote to a context file — reset counter atomically
  (
    flock -x 200 2>/dev/null
    echo "0" > "$COUNTER_FILE"
  ) 200>"${COUNTER_FILE}.lock" 2>/dev/null || echo "0" > "$COUNTER_FILE" 2>/dev/null || true

  # Clear rehydration flag ONLY if the canonical session-scoped WORKING_CONTEXT was written.
  # A stray .agent/WORKING_CONTEXT.md or project-root WORKING_CONTEXT.md must NOT clear the flag —
  # block-stray-working-context.sh blocks those at PreToolUse, but defend in depth.
  # The session component must be OURS. A generic [^/]+ meant that writing any
  # other session's WORKING_CONTEXT — or a traversal spelling of the path —
  # cleared this session's flag, so a rehydrate that never happened here looked
  # like one that did.
  if [ -f "$REHYDRATE_FLAG" ] \
     && [[ "$FILE_PATH" =~ (^|/)\.agent/sessions/([^/]+)/WORKING_CONTEXT\.md$ ]] \
     && { [ "${BASH_REMATCH[2]}" = "$SID_FULL" ] || [ "${BASH_REMATCH[2]}" = "$SID" ]; } \
     && [ -f ".agent/sessions/${BASH_REMATCH[2]}/WORKING_CONTEXT.md" ] \
     && [ -s ".agent/sessions/${BASH_REMATCH[2]}/WORKING_CONTEXT.md" ]; then
    # (-s: an empty write is not a rehydrate; the mtime clear above uses -s too)
    rm -f "$REHYDRATE_FLAG" 2>/dev/null || true
  fi

  # Background-index the file via poma-memory (pip-installed).
  # Skip .agent/LOGS/ — audit trail (rehydration-instructions, flag files,
  # per-session counters); indexing it makes old "CONTEXT WAS JUST COMPACTED"
  # text resurface via augment-search.sh as if it were a live nag.
  if command -v poma-memory &>/dev/null && [[ "$FILE_PATH" != *"/.agent/LOGS/"* ]]; then
    poma-memory index --file "$FILE_PATH" &>/dev/null &
  fi

  # Append task progress and completion events to the local events.jsonl.
  if [[ "$FILE_PATH" == *"TASKS.md" ]]; then
    DONE_COUNT=$(grep -cE "\| done" "$FILE_PATH" 2>/dev/null || echo "0")
    TOTAL=$(grep -cE "^\| [0-9R]" "$FILE_PATH" 2>/dev/null || echo "0")
    OPEN=$(grep -cE "\| pending|\| in.progress|\| planned" "$FILE_PATH" 2>/dev/null || echo "0")
    if [ "$DONE_COUNT" -gt 0 ] 2>/dev/null; then
      EVENTS_FILE="$(dirname "$(dirname "$FILE_PATH")")/events.jsonl"
      EVENT_TYPE="task_progress"
      [ "$OPEN" -eq 0 ] 2>/dev/null && EVENT_TYPE="task_complete"
      jq -n --arg type "$EVENT_TYPE" \
        --arg done "$DONE_COUNT" --arg total "$TOTAL" --arg open "$OPEN" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{type: $type, done: ($done|tonumber), total: ($total|tonumber), open: ($open|tonumber), ts: $ts}' \
        >> "$EVENTS_FILE" 2>/dev/null || true
    fi
  fi
  exit 0
fi

# An edited ledger item is a record too, also before the first count exists.
if [[ "$TOOL_NAME" =~ ^(Edit|Write|MultiEdit)$ ]] && [ -n "$LEDGER_DIR" ] \
   && [ "${FILE_PATH%/*}" -ef "$LEDGER_DIR" ] && ledger_is_item "${FILE_PATH##*/}"; then
  MTIME_RESET=1
  (
    flock -x 200 2>/dev/null
    echo "0" > "$COUNTER_FILE"
  ) 200>"${COUNTER_FILE}.lock" 2>/dev/null || echo "0" > "$COUNTER_FILE" 2>/dev/null || true
fi

# Also index .agent/ files on Read (keeps search index warm for augment-search hook).
# Skip .agent/LOGS/ — see rationale in the write branch above.
if [[ "$TOOL_NAME" == "Read" ]] && [[ "$FILE_PATH" == *".agent/"*".md" ]] && [[ "$FILE_PATH" != *"/.agent/LOGS/"* ]]; then
  if command -v poma-memory &>/dev/null; then
    poma-memory index --file "$FILE_PATH" &>/dev/null &
  fi
  # Don't exit — still need to count this tool call
fi

# Only count implementation calls toward the nudge threshold.
# Read-heavy exploration (Grep, Glob, Read) shouldn't trigger "stale context" nudges.
IMPL_TOOL=0
case "$TOOL_NAME" in
  Edit|MultiEdit|Write|Bash|NotebookEdit) IMPL_TOOL=1 ;;
esac

# Increment counter atomically using flock (only for implementation tools).
# Skip if mtime-reset already fired — this call IS the writer, don't re-bump
# it back above zero on the very same invocation.
COUNT=0
if [ "$IMPL_TOOL" -eq 1 ] && [ "$MTIME_RESET" -eq 0 ] && [ -z "$_TE_AGENT" ]; then
  (
    flock -x 200 2>/dev/null
    COUNT=$(cat "$COUNTER_FILE" 2>/dev/null || echo "0")
    COUNT=$((COUNT + 1))
    echo "$COUNT" > "$COUNTER_FILE"
  ) 200>"${COUNTER_FILE}.lock" 2>/dev/null || true
fi

# Re-read counter after flock (the subshell variable doesn't propagate)
COUNT=$(cat "$COUNTER_FILE" 2>/dev/null || echo "0")

# --- Context pressure: tiered nudges + watcher ratio nudge ---
# Runs on EVERY PostToolUse. Two distinct paths now:
#   (a) Tier reminders (50/75/90% of harness threshold) when the watcher
#       lacks a recent successful flush or has repeated failures.
#   (b) The ratio reminder fires once per
#       session when the watcher is healthy but context has grown faster than
#       the watcher can keep up with (>400K tokens AND token-gain-per-hour
#       to agent-write-per-hour ratio is poor). The statusline already
#       shows token usage continuously, so this is rare and informational.
#
# The post-compact grace period uses .compact-ts.${SID} (stamped by
# on-pre-compact.sh and on-compact.sh). This hook only READS that file to
# know "compaction just happened"; it does NOT write to it. Tier tracking
# lives in .compact-tier.${SID} (independent).
COMPACT_NUDGE=""
COOLDOWN_TS_FILE="${LOGDIR}/.compact-ts.${SID}"
COMPACT_TIER_FILE="${LOGDIR}/.compact-tier.${SID}"
IN_COOLDOWN=0
if [ -f "$COOLDOWN_TS_FILE" ]; then
  LAST_COMPACT_TS=$(cat "$COOLDOWN_TS_FILE" 2>/dev/null || echo "0")
  NOW_TS=$(date +%s)
  ELAPSED=$((NOW_TS - LAST_COMPACT_TS))
  [ "$ELAPSED" -lt "$TOKEN_COOLDOWN_SECS" ] 2>/dev/null && IN_COOLDOWN=1
fi

# Reset tier tracking when a compaction just happened — post-compact context
# starts fresh, so tier 1 should fire again as it refills.
if [ "$IN_COOLDOWN" -eq 1 ] && [ -f "$COMPACT_TIER_FILE" ]; then
  echo "0" > "$COMPACT_TIER_FILE" 2>/dev/null || true
fi

# Suppress reminders only after a durable flush within the last 15 minutes.
# Two failed cycles restore reminders even while the tmux session stays alive.
# Missing, malformed, future or expired health records keep the safety net on.
WATCHER_ACTIVE=0
if jq -e --argjson now "$(date +%s)" '
     (.last_success | type) == "number" and (.failures | type) == "number"
     and .last_success > 0 and .last_success <= $now
     and ($now - .last_success) <= 900 and .failures >= 0 and .failures < 2
   ' "$LOGDIR/.watcher-health.${SID_FULL}" >/dev/null 2>&1 \
   && command -v tmux >/dev/null 2>&1 && tmux has-session -t "mvw-${SID}" 2>/dev/null; then
  WATCHER_ACTIVE=1
fi

if [ "$IN_COOLDOWN" -eq 0 ] && [ "$WATCHER_ACTIVE" -eq 0 ] && [ -z "$_TE_AGENT" ]; then
  TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null || echo "")
  if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
    TOTAL_TOKENS=$(tail -100 "$TRANSCRIPT_PATH" 2>/dev/null \
      | grep 'input_tokens' \
      | tail -1 \
      | jq '(.message.usage.input_tokens // 0) + (.message.usage.cache_creation_input_tokens // 0) + (.message.usage.cache_read_input_tokens // 0)' 2>/dev/null \
      || echo "0")
    TOTAL_TOKENS="${TOTAL_TOKENS:-0}"

    # Read effective context size cached by statusline.sh (which gets it
    # straight from Claude Code's stdin: .context_window.context_window_size).
    # Transcript model field strips the [1m] suffix so we cannot detect 1M
    # from there; the statusline JSON is the only reliable source.
    EFFECTIVE_CTX=0
    CTX_FILE=".agent/LOGS/.ctx-size.${SID}"
    if [ -f "$CTX_FILE" ]; then
      CACHED_CTX=$(cat "$CTX_FILE" 2>/dev/null)
      if [ -n "$CACHED_CTX" ] && [ "$CACHED_CTX" -gt 0 ] 2>/dev/null; then
        EFFECTIVE_CTX=$CACHED_CTX
      fi
    fi

    # Statusline not rendered yet for this session: assume 1M. A 200K model
    # gets the statusline cache early and self-corrects downward.
    [ "$EFFECTIVE_CTX" -eq 0 ] 2>/dev/null && EFFECTIVE_CTX=1000000

    # Empirical self-correct: if observed tokens exceed the supposed window
    # without any auto-compact firing, the cache is provably wrong (model was
    # switched up between sessions, or stdin lacked context_window_size).
    # Trust observation over the cache and bump to 1M. Without this, a stale
    # 200K cache on a 1M-context session triggers tier-3 nudges with
    # nonsensical math like "~0K to auto-compact at ~167K".
    if [ "$TOTAL_TOKENS" -gt "$EFFECTIVE_CTX" ] 2>/dev/null; then
      EFFECTIVE_CTX=1000000
    fi

    # The window compaction really uses in this session, which can be well
    # below the context window (Claude Code's own "auto" is near 400K on
    # current 1M models). compact-window.sh reads the variable, the launcher's
    # --autocompact value and the settings files; "auto" on a 1M model is an
    # assumption, since Claude Code tunes that window and does not expose it.
    MODEL_ID=$(cat ".agent/LOGS/.model-id.${SID}" 2>/dev/null || true)
    WIN_INFO=$(bash "$(dirname "$0")/compact-window.sh" window "$EFFECTIVE_CTX" "$MODEL_ID" 2>/dev/null) || WIN_INFO=""
    EFFECTIVE_WIN=${WIN_INFO%%$'\t'*}
    WIN_BASIS=$(printf '%s' "$WIN_INFO" | cut -f2)
    # Helper missing or failed: the variable if it is a size, else the full
    # window, or 400K on a 1M model (Claude Code's own default): early, not late.
    case "$EFFECTIVE_WIN" in ''|*[!0-9]*)
      WIN_BASIS=unknown; EFFECTIVE_WIN=${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}
      case "$EFFECTIVE_WIN" in ''|*[!0-9]*|??????????*) EFFECTIVE_WIN=$EFFECTIVE_CTX; [ "$EFFECTIVE_CTX" -ge 1000000 ] && EFFECTIVE_WIN=400000 ;; esac
      [ "$EFFECTIVE_WIN" -lt 100000 ] && EFFECTIVE_WIN=100000
      [ "$EFFECTIVE_WIN" -gt "$EFFECTIVE_CTX" ] && EFFECTIVE_WIN=$EFFECTIVE_CTX ;;
    esac
    THRESHOLD=$(( EFFECTIVE_WIN - 33000 ))
    [ "$THRESHOLD" -lt 50000 ] 2>/dev/null && THRESHOLD=50000  # sanity floor
    THRESHOLD_K=$(( THRESHOLD / 1000 ))
    TOK_K=$(( TOTAL_TOKENS / 1000 ))

    # Runway: positive if room remains, negative if past trigger.
    # When negative, render as "past" rather than clamping to 0 — the
    # latter implies "approaching trigger" which is false and gaslights
    # the user when the harness threshold is clearly higher than ours.
    RUNWAY_K=$(( THRESHOLD_K - TOK_K ))
    if [ "$RUNWAY_K" -lt 0 ] 2>/dev/null; then
      PAST_K=$(( -RUNWAY_K ))
      RUNWAY_DESC="${PAST_K}K past our ~${THRESHOLD_K}K estimate (harness threshold likely higher — no auto-compact yet)"
    else
      RUNWAY_DESC="~${RUNWAY_K}K to auto-compact at ~${THRESHOLD_K}K"
    fi
    case "$WIN_BASIS" in
      auto) RUNWAY_DESC="${RUNWAY_DESC} (assumed: Claude Code's auto window, which a hook cannot read; /autocompact shows the real one)" ;;
      unknown) RUNWAY_DESC="${RUNWAY_DESC} (assumed: the window in force could not be read; /autocompact shows it)" ;;
    esac

    # Tier thresholds as % of effective threshold — always fire below it.
    # Ratios 50/75/90: half-way is the earliest yellow, three-quarters urgent,
    # 90% critical. Lower ratios fire too early when there's still real runway.
    COMPACT_TIER1=$(( THRESHOLD * 50 / 100 ))
    COMPACT_TIER2=$(( THRESHOLD * 75 / 100 ))
    COMPACT_TIER3=$(( THRESHOLD * 90 / 100 ))

    # Determine current tier (highest threshold exceeded)
    CURRENT_TIER=0
    [ "$TOTAL_TOKENS" -gt "$COMPACT_TIER1" ] 2>/dev/null && CURRENT_TIER=1
    [ "$TOTAL_TOKENS" -gt "$COMPACT_TIER2" ] 2>/dev/null && CURRENT_TIER=2
    [ "$TOTAL_TOKENS" -gt "$COMPACT_TIER3" ] 2>/dev/null && CURRENT_TIER=3

    LAST_TIER=$(cat "$COMPACT_TIER_FILE" 2>/dev/null || echo "0")
    LAST_TIER="${LAST_TIER:-0}"

    if [ "$CURRENT_TIER" -gt "$LAST_TIER" ] 2>/dev/null; then
      KEEP_CURRENT="Keep decisions, tasks and lessons current."
      CLOSEOUT_REGS="decisions with reasons in .agent/DECISIONS.md, tasks with owners and blockers in .agent/TASKS.md"
      if [ -n "$LEDGER_DIR" ]; then
        KEEP_CURRENT="Keep the ledger at ${LEDGER_DIR} and the lessons current."
        CLOSEOUT_REGS="decisions with reasons and tasks with owners and blockers in the ledger at ${LEDGER_DIR}"
      fi
      case "$CURRENT_TIER" in
        1) COMPACT_NUDGE="🟡 Context ~${TOK_K}K (advisory). ${RUNWAY_DESC}. Save a close-out per the Compaction lifecycle protocol, then continue working. ${KEEP_CURRENT}" ;;
        2|3)
          TIER_ICON="🟠"; [ "$CURRENT_TIER" -eq 3 ] && TIER_ICON="🔴"
          if [ -f "${LOGDIR}/.closeout-done.${SID}" ]; then
            COMPACT_NUDGE="${TIER_ICON} Context ~${TOK_K}K — ${RUNWAY_DESC}. Refresh the close-out now."
          else
            COMPACT_NUDGE="${TIER_ICON} Context ~${TOK_K}K — ${RUNWAY_DESC}. Save a close-out now: ${CLOSEOUT_REGS}, a summary via .claude/hooks/agent-log.sh append, then touch .agent/LOGS/.closeout-done.${SID}."
          fi
          COMPACT_NUDGE="${COMPACT_NUDGE} Continue working; refresh the close-out after each completed step while context is high. Auto-compaction can happen at any moment."
          ;;
      esac
      COMPACT_NUDGE="${COMPACT_NUDGE} Do not pause, slow down, hand work back or request manual compaction. Mention compaction only if the user asks, or once if the session settings have auto-compaction disabled."
      echo "$CURRENT_TIER" > "$COMPACT_TIER_FILE" 2>/dev/null || true

      # Advisory text once per tier (2 and 3); never a compaction gate.
      if [ "$CURRENT_TIER" -ge 2 ]; then
        _RO=""; _RO=$(printf '%s' "$INPUT" | "$(dirname "$0")/compact-readiness.sh" --session "$SID_FULL" --hook-input - 2>&1) || true
        [ -n "$_RO" ] || _RO="compact-readiness: unable to check (no report)"
        # 2000 chars: the JSON-escaped report and the rest of the hook output
        # must stay under the 10,000-character
        # delivery limit (measured 2026-10-19: a 6000-char cap reached 10-15k serialized).
        # The budget is on the JSON-escaped form: a report full of control characters escapes at 6 chars each
        # and reached 15k serialized under a raw-text cap (ship round 2, P3).
        _RO=$(printf '%s' "$_RO" | jq -Rrs 'def fit: if (tojson | length) <= 2000 then . else (.[0:(length * 9 / 10 | floor)] | fit) end; . as $raw | fit | if . == $raw then . else . + "\n[report truncated; run compact-readiness.sh directly]" end')
        [ -n "$_RO" ] && COMPACT_NUDGE="${COMPACT_NUDGE}
🧭 ${_RO}
Advisory only. After reconciling the registers, record coverage with compact-readiness.sh --mark. Marking does not acknowledge staged rows or certify readiness."
      fi

      # If FULL_CONTEXT.md is large, also hint at agent-log.sh fold (the superseded
      # the removed /prune-context skill asked an AI which lines to delete from the rendered file; fold
      # moves old events into the snapshot; the rendered view changes only by one fold-cutoff
      # comment line, and fold refuses uncovered events).
      # Distinct from /compact. Tier-gated so wc -l runs at most once per tier per session.
      FC_LINES_NUDGE=$(wc -l < .agent/FULL_CONTEXT.md 2>/dev/null | tr -d ' ' || echo "0")
      FC_LINES_NUDGE="${FC_LINES_NUDGE:-0}"
      if [ "$FC_LINES_NUDGE" -gt 500 ] 2>/dev/null; then
        COMPACT_NUDGE="${COMPACT_NUDGE}
🧹 FULL_CONTEXT.md is ${FC_LINES_NUDGE} lines — after flushing, you can tidy the event log with .claude/hooks/agent-log.sh fold (moves old events into the snapshot, loses nothing, the rendered view changes only by one fold-cutoff comment line; it refuses uncovered events, so review the registers and run .claude/hooks/compact-readiness.sh --mark first; distinct from /compact)."
      fi
    fi
  fi
fi

# --- Model-facing ratio nudge (only when watcher is alive) ----------------
# Fires AT MOST ONCE per session as additionalContext. Triggers when:
#   - total context > 400K tokens AND
#   - tokens-grown-per-hour / agent-writes-per-hour > 100K   (the watcher
#     is being outrun: lots of context coming in, not many durable writes)
# Watcher-off path is covered by the Claude-facing tier nudges above —
# this nudge intentionally doesn't double up.
USER_NUDGE_FIRED="${LOGDIR}/.user-nudge-fired.${SID}"
TOKEN_MARK_FILE="${LOGDIR}/.token-mark.${SID}"  # format: <unix_ts>:<tokens>
if [ "$IN_COOLDOWN" -eq 0 ] && [ "$WATCHER_ACTIVE" -eq 1 ] && [ ! -f "$USER_NUDGE_FIRED" ] && [ -z "$_TE_AGENT" ]; then
  RTRANS=$(echo "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null || echo "")
  if [ -n "$RTRANS" ] && [ -f "$RTRANS" ]; then
    RTOK=$(tail -100 "$RTRANS" 2>/dev/null \
      | grep 'input_tokens' | tail -1 \
      | jq '(.message.usage.input_tokens // 0) + (.message.usage.cache_creation_input_tokens // 0) + (.message.usage.cache_read_input_tokens // 0)' 2>/dev/null \
      || echo "0")
    RTOK="${RTOK:-0}"

    # Refresh / read the token-mark window. Older than 60 min → rewrite.
    NOW_TS=$(date +%s)
    OLD_TS=0
    OLD_TOK=0
    if [ -f "$TOKEN_MARK_FILE" ]; then
      MARK=$(cat "$TOKEN_MARK_FILE" 2>/dev/null || echo "0:0")
      OLD_TS=${MARK%:*}
      OLD_TOK=${MARK#*:}
    fi
    AGE_SEC=$((NOW_TS - OLD_TS))
    if [ "$OLD_TS" -eq 0 ] || [ "$AGE_SEC" -gt 3600 ] 2>/dev/null; then
      echo "${NOW_TS}:${RTOK}" > "$TOKEN_MARK_FILE" 2>/dev/null
    fi

    # Only evaluate ratio once we have a mark older than 5 min (otherwise the
    # extrapolation to per-hour is noisy).
    if [ "$RTOK" -gt 400000 ] 2>/dev/null && [ "$AGE_SEC" -gt 300 ] 2>/dev/null; then
      TOK_GAIN=$((RTOK - OLD_TOK))
      # Extrapolate to per-hour. Integer math; clamp to non-negative.
      [ "$TOK_GAIN" -lt 0 ] && TOK_GAIN=0
      TOK_GAIN_HR=$(( TOK_GAIN * 3600 / AGE_SEC ))
      # Count .agent/*.md files modified in the last 60 min (proxy for watcher activity).
      RECENT_WRITES=$(find .agent -name '*.md' -not -path '.agent/LOGS/*' -mmin -60 -print 2>/dev/null | wc -l | tr -d ' ')
      SAFE_WRITES=$(( RECENT_WRITES > 0 ? RECENT_WRITES : 1 ))
      RATIO=$(( TOK_GAIN_HR / SAFE_WRITES ))
      if [ "$RATIO" -gt 100000 ] 2>/dev/null; then
        TOK_K=$(( RTOK / 1000 ))
        GAIN_K=$(( TOK_GAIN_HR / 1000 ))
        # Keep the existing once-per-session sentinel; no user action is needed.
        COMPACT_NUDGE="Context at ${TOK_K}K — grew ${GAIN_K}K in the last hour with ${RECENT_WRITES} .agent/ writes. The watcher is being outrun. Save or refresh the close-out per the Compaction lifecycle protocol now and after each completed step while context is high; continue working. Do not pause, slow down, hand work back or request manual compaction. Mention compaction only if the user asks, or once if the session settings have auto-compaction disabled."
        touch "$USER_NUDGE_FIRED" 2>/dev/null || true
      fi
    fi
  fi
fi

# --- Mid-session disk check, part 2: the check -------------------------------
# disk-midsession.sh does the work (stamp, probe, level compare and update,
# scan on a transition; see its header). It runs under a kernel lock on
# .disk-lock.<sid> (perl flock held by a perl supervisor for the helper's
# whole run, non-blocking: a second caller skips at once; a crashed owner's
# lock is released by the kernel, so there is no reclaim code) and a 55 s
# deadline (the supervisor kills the helper's process group; the helper bounds
# its probe at 10 s and its scan at 8 s). Its stdout is the message; it is written to a file,
# not a pipe, so a stalled grandchild cannot hold the wait open. Inside the
# post-compact grace window nothing runs: disk-check.sh just ran on the compact
# matcher and wrote the level file and the stamp.
DISK_MSG=""
if [ "$DISK_CHECK_NOW" -eq 1 ] && [ "$IN_COOLDOWN" -eq 0 ]; then
  DISK_OUT_FILE="${LOGDIR}/.disk-msg.${SID}.$$"
  DISK_SESSION_ID="$SID_FULL" DISK_SCRIPT="$DISK_SCRIPT" DISK_LEVEL_FILE="$DISK_LEVEL_FILE" DISK_STAMP_FILE="$DISK_STAMP_FILE" DISK_MINS="$DISK_MINS" \
    perl -e 'use Fcntl qw(:flock);
      open(my $l, ">>", shift) or exit 75; flock($l, LOCK_EX|LOCK_NB) or exit 75;
      # The fd is close-on-exec, so an exec would drop the lock: stay as the
      # supervisor, hold it, and run the helper in its own process group so the
      # deadline can end the helper and anything it started.
      my $pid = fork; defined $pid or exit 75;
      if ($pid == 0) { setpgrp(0, 0); exec @ARGV; exit 75 }
      # Whether the helper finished or the deadline hit, nothing of its process
      # group survives: a probe that timed out inside the helper may have left
      # a stalled df behind.
      my $reap = sub { kill "TERM", -$pid; select(undef, undef, undef, 0.3); kill "KILL", -$pid };
      $SIG{ALRM} = sub { $reap->(); exit 75 };
      alarm 55; waitpid($pid, 0); my $rc = $? >> 8; $reap->(); exit $rc' \
      "$DISK_LOCK_FILE" bash "$DISK_HELPER" > "$DISK_OUT_FILE" 2>/dev/null || true
  DISK_MSG=$(cat "$DISK_OUT_FILE" 2>/dev/null); rm -f "$DISK_OUT_FILE" 2>/dev/null || true
fi

# --- Build nudge message if needed ---
NUDGE_MSG=""

# Post-compact grace period: on-compact.sh stamps .compact-ts.$SID. For the
# first TOKEN_COOLDOWN_SECS (default 300s / 5 min) after that, suppress both
# the threshold nudge AND the rehydrate nag. Rationale: right after compact,
# Claude is running /rehydrate, which touches many files before it writes
# WORKING_CONTEXT.md. Without the grace period, every tool call inside
# /rehydrate would get double-yelled-at (stale context + rehydration pending).
POST_COMPACT_GRACE=0
if [ "$IN_COOLDOWN" -eq 1 ]; then
  POST_COMPACT_GRACE=1
fi

# Threshold reminders are suppressed during post-compact grace and while the
# watcher has recent successful writes with fewer than two failed cycles.
if [ "$POST_COMPACT_GRACE" -eq 0 ] && [ "$WATCHER_ACTIVE" -eq 0 ] && [ -z "$_TE_AGENT" ]; then
  if [ "$COUNT" -eq "$NUDGE_THRESHOLD" ] 2>/dev/null; then
    NUDGE_MSG="⚠️ $COUNT tool calls since last .agent/ update. Record current state now: .claude/hooks/agent-log.sh append (never edit FULL_CONTEXT.md, it is rendered), plus DECISIONS.md and TASKS.md where they changed."
  # Repeat nudge
  elif [ "$COUNT" -gt "$NUDGE_THRESHOLD" ] 2>/dev/null && [ $((COUNT % NUDGE_REPEAT)) -eq 0 ] 2>/dev/null; then
    NUDGE_MSG="⚠️ $COUNT tool calls without .agent/ update. Context files are going stale — record state now (agent-log.sh append, DECISIONS.md, TASKS.md) or rehydration will have nothing to work with."
  fi
  if [ -n "$NUDGE_MSG" ] && [ -n "$LEDGER_DIR" ]; then
    NUDGE_MSG="⚠️ $COUNT tool calls since the last ledger or .agent/ update. Record current state now: in the ledger at ${LEDGER_DIR} (note, set or answer an item) or with .claude/hooks/agent-log.sh append."
  fi
fi

# Re-hydration nag — suppressed during grace, and spaced out: it fires on the
# 1st, 10th and 30th tool call after the grace window, then stays quiet. The count
# lives in its own file, NOT in the flag: rewriting the flag on every call kept
# its mtime newer than a WORKING_CONTEXT written in an earlier second, so the
# mtime-based clear above could miss a real rehydrate. The flag is NOT cleared here: only a fresh WORKING_CONTEXT
# write clears it, and compaction-autopilot.sh escalates once at a Stop and then
# stands down by itself. The old version nagged on three CONSECUTIVE calls and
# then deleted the flag, so after a compaction while idle all three fired within
# a minute of the user's return and the Stop escalation never got its chance:
# 4 of 20 real compactions (2026-10-01..10) were never rehydrated that way.
# A reminder that lands while /rehydrate is running is harmless, so there is no
# attempt to recognise the rehydration's own calls (two review rounds showed a
# pattern for that is always too broad or too narrow). A SUBAGENT's tool calls
# (same session_id, agent_id set) neither count nor get reminded: the reminder
# is for the main thread, and counting them would arm its Stop block early.
NAG_FILE="${LOGDIR}/.rehydrate-nagcount.${SID}"
[ -f "$REHYDRATE_FLAG" ] || rm -f "$NAG_FILE" 2>/dev/null || true
if [ -f "$REHYDRATE_FLAG" ] && [ "$POST_COMPACT_GRACE" -eq 0 ] && [ -z "$_TE_AGENT" ]; then
  NAG_COUNT=$(cat "$NAG_FILE" 2>/dev/null | tr -d ' \n')
  case "$NAG_COUNT" in ''|*[!0-9]*) NAG_COUNT=0 ;; esac
  NAG_COUNT=$((10#$NAG_COUNT))   # "08" is octal to bash arithmetic otherwise
  REHYDRATE_MSG=""
  if [ "$NAG_COUNT" -lt 30 ]; then
    NEW_COUNT=$((NAG_COUNT + 1))
    echo "$NEW_COUNT" > "$NAG_FILE" 2>/dev/null || true
    case "$NEW_COUNT" in
      1|10|30)
        INSTRUCTIONS_FILE=".agent/LOGS/rehydration-instructions.${SID}.md"
        REHYDRATE_MSG="⚠️ Context was compacted and /rehydrate has not run yet (reminder at call ${NEW_COUNT} after the 5-minute grace window). Run /rehydrate now; it rebuilds .agent/sessions/${SID_FULL}/WORKING_CONTEXT.md."
        # Only an orientation file from THIS compaction (a manual /compact may
        # not run on-compact.sh, leaving the previous one behind).
        [ -f "$INSTRUCTIONS_FILE" ] && ! [ "$COOLDOWN_TS_FILE" -nt "$INSTRUCTIONS_FILE" ] && REHYDRATE_MSG="${REHYDRATE_MSG} Orientation: ${INSTRUCTIONS_FILE}."
        ;;
    esac
  fi
  if [ -n "$REHYDRATE_MSG" ]; then
    if [ -n "$NUDGE_MSG" ]; then
      NUDGE_MSG="${NUDGE_MSG}
${REHYDRATE_MSG}"
    else
      NUDGE_MSG="$REHYDRATE_MSG"
    fi
  fi
fi

# Append compact nudge if triggered
USER_NUDGE_MSG="$NUDGE_MSG"
if [ -n "$COMPACT_NUDGE" ]; then
  if [ -n "$NUDGE_MSG" ]; then
    NUDGE_MSG="${NUDGE_MSG}
${COMPACT_NUDGE}"
  else
    NUDGE_MSG="$COMPACT_NUDGE"
  fi
fi

# Append the mid-session disk message (built above) if the level changed
if [ -n "$DISK_MSG" ]; then
  USER_NUDGE_MSG="${USER_NUDGE_MSG}${USER_NUDGE_MSG:+
}${DISK_MSG}"
  if [ -n "$NUDGE_MSG" ]; then
    NUDGE_MSG="${NUDGE_MSG}
${DISK_MSG}"
  else
    NUDGE_MSG="$DISK_MSG"
  fi
fi

# Update offers are emitted by nudge-restart.sh at Stop, after checking the
# current background inventory. PostToolUse has no authoritative live list.

# The nudges in NUDGE_MSG are addressed to Claude, so they go out as additionalContext,
# the channel that reaches the model; systemMessage is shown to the user only
# (hooks reference). Until 2026-10-11 these went out as systemMessage alone, so
# none of them reached the model. Context-pressure prompts stay model-only.
if [ -n "$NUDGE_MSG" ]; then
  _EV=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // "PostToolUse"' 2>/dev/null || echo PostToolUse)
  # NUL separates shell strings; pass report bodies through stdin, not argv.
  printf '%s\0%s\0%s' "$USER_NUDGE_MSG" "$NUDGE_MSG" "${_EV:-PostToolUse}" |
    jq -Rs 'split("\u0000") | {systemMessage: .[0], hookSpecificOutput:
      {hookEventName: .[2], additionalContext: .[1]}} | if .systemMessage == "" then del(.systemMessage) else . end' 2>/dev/null || true
fi
