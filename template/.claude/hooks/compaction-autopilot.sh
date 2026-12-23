#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures.
_hook_error() {
  echo "compaction-autopilot.sh failed at line $1: $2" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — make the pre-compaction close-out happen by itself.
# Triggered by: PostToolUse (all tools) and Stop.
#
# The problem this exists for, measured on one real session: at 86% context
# NOTHING Claude-facing had fired. The 50/75/90 tier nudges in log-tool-event.sh
# are gated on the context-watcher being OFF, on the reasoning that the watcher
# keeps .agent/ fresh so tiers would be noise. The watcher was alive, so all
# three suppressed and no tier file was ever created. Only a user-facing ratio
# nudge fired, once, to the human — who then had to ask for the close-out by
# hand.
#
# That suppression conflates two different things. The watcher keeps the
# NARRATIVE fresh: it auto-flushes events all session. It cannot do the
# SYNTHESIS — structured DECISIONS entries with the reasoning, a TASKS table
# saying who each open item is blocked on, a close-out summary. Only the session
# can write those. So this hook is deliberately EXEMPT from the watcher rule.
#
# Two stages, because forcing should be the last resort:
#
#   SOFT  (>= MEGAVIBE_CLOSEOUT_SOFT_PCT, default 85) — PostToolUse
#         additionalContext. Lands on the very next tool call, so it reaches a
#         working session immediately rather than waiting for a turn boundary.
#         Repeats every REMIND_EVERY tool calls while un-answered, because one
#         line mid-flight is easy to scroll past.
#
#   HARD  (>= MEGAVIBE_CLOSEOUT_HARD_PCT, default 95) — Stop hook returning
#         decision:"block". That refuses to end the turn and hands back the
#         close-out instruction. Verified against the 2.1.266 binary: `decision`
#         - "block" for PostToolUse/Stop/UserPromptSubmit hooks, with `reason`
#         as the explanation. Only at 95, because a hook that can stop a session
#         ending is the most dangerous thing in this repo — at that point the
#         alternative is losing the context anyway.
#
# THE BLOCK IS BOUNDED THREE WAYS, and all three must hold or a session could
# become unable to finish:
#   1. stop_hook_active in the input — the harness sets it once a Stop hook has
#      already blocked. "return success while it's true" is the documented
#      contract, so we exit 0 immediately.
#   2. A once-per-session flag file. Blocking twice is a loop, not a reminder.
#   3. Any failure to measure = no block. Silence is never grounds for forcing.
#
# The session signals it is done by writing .closeout-done.<sid>, which
# agent-log.sh does NOT do for it — the session writes it deliberately after the
# synthesis, so "I logged something" cannot be mistaken for "I closed out".
#
# Opt out entirely with MEGAVIBE_CLOSEOUT=0.

[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0
[ "${MEGAVIBE_CLOSEOUT:-1}" != "0" ] || exit 0

INPUT=$(cat)
EVENT=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // ""' 2>/dev/null) || exit 0
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null | cut -c1-12)
SID="${SID:-default}"

# A subagent's tool calls (same session_id, agent_id set) must not run the
# PARENT's close-out: they measured the subagent's transcript against the
# parent's window and could tell the subagent to mark the parent closed out.
[ -z "$(printf '%s' "$INPUT" | jq -r '.agent_id // ""' 2>/dev/null)" ] || exit 0

LOGDIR=".agent/LOGS"
mkdir -p "$LOGDIR" 2>/dev/null || true
DONE_FLAG="${LOGDIR}/.closeout-done.${SID}"
BLOCKED_FLAG="${LOGDIR}/.closeout-blocked.${SID}"
COUNT_FILE="${LOGDIR}/.closeout-count.${SID}"

SOFT_PCT="${MEGAVIBE_CLOSEOUT_SOFT_PCT:-85}"
HARD_PCT="${MEGAVIBE_CLOSEOUT_HARD_PCT:-95}"
REMIND_EVERY="${MEGAVIBE_CLOSEOUT_REMIND_EVERY:-25}"
case "$SOFT_PCT" in ''|*[!0-9]*) SOFT_PCT=85 ;; esac
case "$HARD_PCT" in ''|*[!0-9]*) HARD_PCT=95 ;; esac
case "$REMIND_EVERY" in ''|*[!0-9]*) REMIND_EVERY=25 ;; esac

# --- REHYDRATE comes first, always -----------------------------------------
# Before the context measurement on purpose: it acts on a flag, not on a guess
# about window size, so a session whose size cannot be read still gets it (it
# used to sit behind the measurement and silently never fire there).
# Sequencing, deliberate: right after a compaction the window is nearly empty,
# so the close-out thresholds cannot be met and these two can never contend for
# the same Stop. The precedence is stated anyway, because "they cannot collide"
# is exactly the assumption that stops being true after someone tunes a
# threshold. Rehydrate wins: when its Stop block fires, this hook does nothing
# else on that event.
#
# on-compact.sh (SessionStart:compact) sets .needs-rehydration when the working
# context is stale; it is the only writer, because PreCompact also fires for a
# compaction that fails or is cancelled;
# log-tool-event.sh clears it the moment WORKING_CONTEXT.md is written. So the
# flag being gone is proof the work happened, not a promise that it will.
REHYDRATE_FLAG="${LOGDIR}/.needs-rehydration.${SID}"
R_BLOCKED="${LOGDIR}/.rehydrate-blocked.${SID}"
REHYDRATE_TASK='Run /rehydrate NOW, before anything else. The last compaction
left the working context stale, and every answer until it is rebuilt is guesswork
dressed as recall.'

# One reminder policy, not two: the soft reminders come from log-tool-event.sh,
# which honours the 5-minute grace window and ignores subagents' tool
# calls. This hook adds only the hard stage: one blocked Stop, and only after at
# least one of those reminders was delivered (its count file exists), so it can
# never fire before /rehydrate has had a turn. After that block the session has
# been told and chose to carry on: stand down. The flag itself stays until a
# WORKING_CONTEXT write clears it, and a pending rehydrate never silences the
# close-out logic below.
R_NAGCOUNT="${LOGDIR}/.rehydrate-nagcount.${SID}"
if [ "$EVENT" = "Stop" ] && [ -f "$REHYDRATE_FLAG" ] && [ ! -f "$R_BLOCKED" ] && [ -s "$R_NAGCOUNT" ]; then
  ACTIVE=$(printf '%s' "$INPUT" | jq -r '.stop_hook_active // false' 2>/dev/null) || ACTIVE="true"
  [ "$ACTIVE" = "true" ] && exit 0
  # Block only if the once-only marker was actually written: a marker that
  # cannot be persisted (permissions, full disk) would make this block every
  # turn, and an infrastructure failure must never trap the session.
  : > "$R_BLOCKED" 2>/dev/null || exit 0
  jq -n --arg r "$REHYDRATE_TASK" '{decision:"block", reason:$r}' 2>/dev/null || true
  exit 0
fi

# Already closed out this fill cycle: ongoing refreshes follow the protocol;
# no further close-out reminders or Stop blocks are needed. (After the
# rehydrate block on purpose: a stale .closeout-done from an earlier fill
# cycle must not swallow the rehydrate escalation.)
[ -f "$DONE_FLAG" ] && exit 0

# --- measure, fresh, every time -------------------------------------------
# Not the .token-mark file: on the session that motivated this hook, that mark
# said 75% while the statusline said 86%, because it only updates on certain
# tool events. Reading the transcript here costs one tail and is never stale.
PCT=0
TRANSCRIPT=$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null) || TRANSCRIPT=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  TOKENS=$(tail -100 "$TRANSCRIPT" 2>/dev/null \
    | grep 'input_tokens' | tail -1 \
    | jq '(.message.usage.input_tokens // 0) + (.message.usage.cache_creation_input_tokens // 0) + (.message.usage.cache_read_input_tokens // 0)' 2>/dev/null || echo 0)
  TOKENS="${TOKENS:-0}"
  # Context window, cached by statusline.sh from the harness's own
  # context_window_size — the transcript's model field strips the [1m] suffix,
  # so it cannot tell a 1M session from a 200K one.
  CTX=$(cat "${LOGDIR}/.ctx-size.${SID}" 2>/dev/null || echo 0)
  case "$CTX" in ''|*[!0-9]*) CTX=0 ;; esac
  case "$TOKENS" in ''|*[!0-9]*) TOKENS=0 ;; esac
  if [ "$CTX" -gt 0 ] && [ "$TOKENS" -gt 0 ]; then
    # Percent of the point where THIS session compacts, not of the context
    # window: Claude Code's own "auto" compacts a 1M model near 400K, and a
    # user's window can be lower still. compact-window.sh gives the window in
    # force; compaction runs about 33K below it.
    MODEL_ID=$(cat "${LOGDIR}/.model-id.${SID}" 2>/dev/null || true)
    WIN_INFO=$(bash "$(dirname "$0")/compact-window.sh" window "$CTX" "$MODEL_ID" 2>/dev/null) || WIN_INFO=""
    WIN=${WIN_INFO%%$'\t'*}
    WIN_BASIS=$(printf '%s' "$WIN_INFO" | cut -f2)
    WIN_WHERE=$(printf '%s' "$WIN_INFO" | cut -f3)
    # Helper missing or failed: the variable if it is a size, else the full
    # window, or 400K on a 1M model (Claude Code's own default): early, not late.
    case "$WIN" in ''|*[!0-9]*)
      WIN_BASIS=unknown; WIN=${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}
      case "$WIN" in ''|*[!0-9]*|??????????*) WIN=$CTX; [ "$CTX" -ge 1000000 ] && WIN=400000 ;; esac
      [ "$WIN" -lt 100000 ] && WIN=100000
      [ "$WIN" -gt "$CTX" ] && WIN=$CTX ;;
    esac
    POINT=$(( WIN - 33000 ))
    [ "$POINT" -lt 50000 ] && POINT=50000
    PCT=$(( TOKENS * 100 / POINT ))
  fi
fi
# Could not measure → do nothing at all. Never force on a guess.
[ "$PCT" -gt 0 ] || exit 0

# Name the point the percentage is measured against, and say when it is an
# assumption rather than a reading.
POINT_K=$(( POINT / 1000 ))
case "$WIN_BASIS" in
  auto) PCT_OF="of ~${POINT_K}K, the point where Claude Code's auto window is assumed to compact (a hook cannot read that window; /autocompact shows it)" ;;
  unknown) PCT_OF="of ~${POINT_K}K, an assumption (the window in force could not be read; /autocompact shows it)" ;;
  *) [ -n "${WIN_WHERE:-}" ] || WIN_WHERE="the model's full window"
     PCT_OF="of ~${POINT_K}K, where this session auto-compacts (${WIN_WHERE})" ;;
esac

# --- Ledger (opt-in; see ledger-path.sh): LEDGER_DIR stays empty without one ---
LEDGER_DIR=""; _LH="${0%/*}/ledger-path.sh"; [ -f "$_LH" ] || _LH="${HOME:-/nonexistent}/.megavibe/template/.claude/hooks/ledger-path.sh"
[ -f "$_LH" ] && . "$_LH" && ledger_find
CLOSEOUT_REGS='1. Append the decisions of this session to .agent/DECISIONS.md — each with the
   reasoning, so nobody re-derives it. Not a list of what changed.
2. Update .agent/TASKS.md with open tasks, owners and blockers.'
[ -z "$LEDGER_DIR" ] || CLOSEOUT_REGS="1. Record the decisions of this session in the ledger at ${LEDGER_DIR} — each
   with the reasoning, so nobody re-derives it. Not a list of what changed.
2. Update the open tasks there, with owners and blockers."
CLOSEOUT_TASK='Save a close-out now, then continue working:
'"${CLOSEOUT_REGS}"'
3. Write one close-out summary via .claude/hooks/agent-log.sh append: what
   shipped, what was corrected, what must not be re-derived.
4. Then run: touch .agent/LOGS/.closeout-done.'"${SID}"'
While context is high, refresh this close-out after each completed step;
auto-compaction can happen at any moment. Continue working without pausing,
slowing down or handing work back because of context level. Never request
manual compaction or announce waiting for it. Mention compaction only if the
user asks, or once if the session settings have auto-compaction disabled.'

# --- HARD: Stop hook, refuse to end the turn ------------------------------
if [ "$EVENT" = "Stop" ] && [ "$PCT" -ge "$HARD_PCT" ]; then
  # The harness sets this once a Stop hook has already blocked. Documented
  # contract: return success while it is true. Ignoring it is how a session
  # becomes unable to end.
  ACTIVE=$(printf '%s' "$INPUT" | jq -r '.stop_hook_active // false' 2>/dev/null) || ACTIVE="true"
  [ "$ACTIVE" = "true" ] && exit 0
  [ -f "$BLOCKED_FLAG" ] && exit 0          # once per session, never a loop
  : > "$BLOCKED_FLAG" 2>/dev/null || exit 0   # same rule as the rehydrate block
  jq -n --arg r "Context is at ${PCT}% ${PCT_OF}. ${CLOSEOUT_TASK}" \
    '{decision:"block", reason:$r}' 2>/dev/null || true
  exit 0
fi

# --- SOFT: PostToolUse, lands on the next tool call -----------------------
if [ "$EVENT" = "PostToolUse" ] && [ "$PCT" -ge "$SOFT_PCT" ]; then
  N=$(cat "$COUNT_FILE" 2>/dev/null || echo 0)
  case "$N" in ''|*[!0-9]*) N=0 ;; esac
  if [ "$N" -eq 0 ] || [ $(( N % REMIND_EVERY )) -eq 0 ]; then
    jq -n --arg c "Context is at ${PCT}% ${PCT_OF} (soft threshold ${SOFT_PCT}%). ${CLOSEOUT_TASK}" \
      '{hookSpecificOutput:{hookEventName:"PostToolUse", additionalContext:$c}}' 2>/dev/null || true
  fi
  echo $(( N + 1 )) > "$COUNT_FILE" 2>/dev/null || true
fi

exit 0
