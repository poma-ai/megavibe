#!/bin/bash
# DO NOT use set -e — this hook must never block Claude.
# Megavibe — whether this session is working on a turn, for other processes (a coordinator deciding whether it may
# type into the session's pane). UserPromptSubmit writes "busy <epoch>", Stop writes "idle <epoch>", to
# ~/.megavibe/sessions-state/<session id>.busy (beside the status line's <session id>.json). A reader treats a missing
# or unreadable file as busy; an old "idle" is only as good as the last turn end, so `node session steer` also checks the
# session's screen. Nothing outside ~/.megavibe is written; MEGAVIBE_SESSION_STATE=0
# turns it off. Registered on UserPromptSubmit and Stop; the event name in the hook input says which.
set -u
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0
[ "${MEGAVIBE_SESSION_STATE:-1}" != 0 ] || exit 0
IN=$(cat)   # whole: a long pasted prompt must not cut the JSON and skip the write
case "$(printf '%s' "$IN" | jq -r '.hook_event_name // ""' 2>/dev/null)" in UserPromptSubmit) ST=busy ;; Stop) ST=idle ;; *) exit 0 ;; esac
SID=$(printf '%s' "$IN" | jq -r '.session_id // ""' 2>/dev/null) || exit 0
[[ "$SID" =~ ^[A-Za-z0-9-]{1,64}$ ]] || exit 0
D="${MEGAVIBE_HOME:-$HOME/.megavibe}/sessions-state"
( umask 077; mkdir -p "$D" 2>/dev/null \
  && printf '%s %s\n' "$ST" "$(date +%s)" > "$D/$SID.busy.$$" 2>/dev/null \
  && mv -f "$D/$SID.busy.$$" "$D/$SID.busy" 2>/dev/null ) || rm -f "$D/$SID.busy.$$" 2>/dev/null
exit 0
