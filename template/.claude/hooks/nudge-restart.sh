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
# This fires on the main session’s Stop and prints one offer per update,
# led by the task inventory. It never blocks and never forces an
# exit: the restart stays a /megavibe-restart the human chooses to run.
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
SID=$(printf '%s' "$INPUT" | jq -er '
  select((.agent_id // "") == "" and ((.transcript_path // "" | contains("/subagents/agent-")) | not)) |
  .session_id | strings | select(test("\\A[A-Za-z0-9-]{1,64}\\z"))
  ' 2>/dev/null) || exit 0

# Once per session: the flag is keyed by session AND the version we nudged
# toward, so a second, newer update in the same session nudges again.
FLAG="$MV_HOME/.restart-nudged.${SID}.${NEWVER}"
[ -e "$FLAG" ] && exit 0
# A live inventory gets a separate notice and leaves the offer pending.
rc=0
TASKS=$(printf '%s' "$INPUT" | bash "$MV_HOME/scripts/restart.sh" tasks "$SID" --stop-input 2>/dev/null) || rc=$?
case "$rc" in
  3)
    FLAG="$FLAG.busy"
    [ -e "$FLAG" ] && exit 0
    OFFER="Megavibe updated. The restart offer will wait for these tasks to finish."
    ;;
  0)
    OFFER="Megavibe updated since this session started. Run /megavibe-restart to update and resume this conversation. Finish any work you still need first."
    ;;
  *) exit 0 ;;
esac
JSON=$(printf '%s\n\n%s' "$TASKS" "$OFFER" | jq -Rs '{systemMessage: .}' 2>/dev/null) || exit 0
# Claim the one-shot flag only after rendering a deliverable message.
(set -o noclobber; : > "$FLAG") 2>/dev/null || exit 0
printf '%s\n' "$JSON"
exit 0
