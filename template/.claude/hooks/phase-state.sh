#!/bin/bash
# DO NOT use set -e — advisory hook, always exits 0, prints nothing.
# SessionStart (startup|resume|clear) -> phase chat; SessionEnd -> remove the phase file. Runs in every initialised project and every session in it
# (no .agent guard, not tied to dispatch; without jq it does nothing, so a stale file stays until the session id is reused): megavibe-observer reads ~/.megavibe/phase/<session id>. A compact keeps the phase.
[ "${MEGAVIBE_PHASE:-}" != 0 ] || exit 0   # MEGAVIBE_PHASE=0 (env block of settings, user or project) switches the feature off
command -v jq &>/dev/null || exit 0
INFO=$(cat | jq -r '[(.hook_event_name // ""), (.session_id // ""), (.source // "")] | map(tostring) | if any(.[]; test("[\u0000-\u001f\u007f]")) then "" else join("\u001f") end' 2>/dev/null) || exit 0
IFS=$'\037' read -r HEV SID SRC <<< "$INFO"
[[ $SID =~ ^[0-9A-Za-z-]{1,64}$ ]] || exit 0
case "$HEV" in
  SessionStart) [ "$SRC" != compact ] || exit 0
    P="${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/phase.sh"
    [ -f "$P" ] && bash "$P" chat "$SID" >/dev/null 2>&1
    D="${MEGAVIBE_HOME:-$HOME/.megavibe}/phase"   # files of killed or crashed sessions never see SessionEnd: drop those untouched for 7 days
    [ -d "$D" ] && [ ! -L "$D" ] && find "$D" -maxdepth 1 -type f -mtime +7 -exec rm -f {} + >/dev/null 2>&1 ;;
  SessionEnd) D="${MEGAVIBE_HOME:-$HOME/.megavibe}/phase"; [ -L "$D" ] || rm -f "$D/$SID" 2>/dev/null ;;
esac
exit 0
