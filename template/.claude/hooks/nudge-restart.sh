#!/bin/bash
# DO NOT use set -e — a hook must never fail the turn.
set -u

# Megavibe — nudge to restart when this session is running stale hooks/agents.
#
# Hooks, subagents and the appended system prompt are read once, at process
# launch. When another session (or the 24h auto-check) updates megavibe, the
# running process keeps the OLD ones until it is relaunched. The wrapper writes
# the new version to ~/.megavibe/.update-applied; the launch version is in
# $MEGAVIBE_LAUNCH_VERSION. When they differ, this process is stale.
#
# This fires on Stop — the turn boundary, a harmless phase between commands —
# and prints a bounded inventory, once per update and session. It never blocks
# or forces an exit: the restart stays a /megavibe-restart the human chooses to run.
#
# Triggered by: Stop. Exit 0 always.

[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

MV_HOME="${MEGAVIBE_HOME:-${HOME:-/tmp}/.megavibe}"
APPLIED="$MV_HOME/.update-applied"
[ -f "$APPLIED" ] || exit 0

LAUNCH="${MEGAVIBE_LAUNCH_VERSION:-}"
# No baseline, or it says "unknown" → can't tell staleness, stay silent.
case "$LAUNCH" in ""|unknown) exit 0 ;; esac

NEWVER=$(cat "$APPLIED" 2>/dev/null || echo "")
[ -n "$NEWVER" ] || exit 0
[ "$NEWVER" != "$LAUNCH" ] || exit 0   # already current

INPUT=$(cat 2>/dev/null || echo "")
SID=$(printf '%s' "$INPUT" | jq -ers '
  select(length == 1) | .[0] | select(type == "object") |
  select(.hook_event_name == "Stop" and (.stop_hook_active // false) == false and
    (.agent_id // "") == "" and ((.transcript_path // "" | contains("/subagents/agent-")) | not)) |
  .session_id | strings | select(test("\\A[A-Za-z0-9-]{1,64}\\z"))
  ' 2>/dev/null) || exit 0
# Version text also becomes a filename component.
case "$NEWVER" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
FLAG="$MV_HOME/.restart-nudged.${SID}.${NEWVER}"
[ -e "$FLAG" ] && exit 0
# Unknown is never empty: do not fall back to a possibly stale saved snapshot.
COUNT=$(printf '%s' "$INPUT" | jq -er '
  .background_tasks | select(type == "array") |
  select(all(.[]; type == "object" and (.id | type == "string" and length > 0) and
    (.status | type == "string" and length > 0))) |
  map(select(.status == "running")) | length
  ' 2>/dev/null) || exit 0
TASKS=$(printf '%s' "$INPUT" | bash "$(dirname "$0")/watch-background.sh" --inventory 2>/dev/null) || exit 0
[ -n "$TASKS" ] || exit 0
if [ "$COUNT" -gt 0 ]; then
  FLAG="$FLAG.busy"
  [ -e "$FLAG" ] && exit 0
  OFFER="Megavibe updated. The restart offer will wait for these tasks to finish."
else
  OFFER="Megavibe updated since this session started. Run /megavibe-restart to update and resume this conversation. Finish any work you still need first."
fi
JSON=$(printf '%s\n\n%s' "$TASKS" "$OFFER" | jq -Rs '{systemMessage: .}' 2>/dev/null) || exit 0
# Claim only after rendering a deliverable message; failures can retry later.
(set -o noclobber; : > "$FLAG") 2>/dev/null || exit 0
# A closed output pipe must not kill the hook or consume an undelivered notice.
trap 'rm -f "$FLAG"; exit 0' PIPE
printf '%s\n' "$JSON" 2>/dev/null || rm -f "$FLAG"
exit 0
