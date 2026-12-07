#!/bin/bash
# DO NOT use set -e — advisory hook, always exits 0; prints only the work-phase instruction on SessionStart, and only when enabled.
# Opt-in: MEGAVIBE_PHASE=1 (env block of ~/.claude/settings.json or a project's settings.local.json). Unset or anything else: no output, no files.
# SessionStart (startup|resume|clear) -> phase chat; SessionEnd -> remove the phase file. Every SessionStart source (a compact included) prints the
# work-phase instruction for the main thread: it lives only here, so a user who has not opted in pays no bytes. Runs in every initialised project and
# every session in it (no .agent guard, not tied to dispatch; without jq it does nothing, so a stale file stays until the session id is reused):
# megavibe-observer reads ~/.megavibe/phase/<session id>. A compact keeps the phase.
[ "${MEGAVIBE_PHASE:-}" = 1 ] || exit 0
command -v jq &>/dev/null || exit 0
INFO=$(cat | jq -r '[(.hook_event_name // ""), (.session_id // ""), (.source // "")] | map(tostring) | if any(.[]; test("[\u0000-\u001f\u007f]")) then "" else join("\u001f") end' 2>/dev/null) || exit 0
IFS=$'\037' read -r HEV SID SRC <<< "$INFO"
[[ $SID =~ ^[0-9A-Za-z-]{1,64}$ ]] || exit 0
case "$HEV" in
  SessionStart)
    if [ "$SRC" != compact ]; then
      P="${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/phase.sh"
      [ -f "$P" ] && bash "$P" chat "$SID" >/dev/null 2>&1
      D="${MEGAVIBE_HOME:-$HOME/.megavibe}/phase"   # files of killed or crashed sessions never see SessionEnd: drop those untouched for 7 days
      [ -d "$D" ] && [ ! -L "$D" ] && find "$D" -maxdepth 1 -type f -mtime +7 -exec rm -f {} + >/dev/null 2>&1
    fi
    printf '%s\n' 'Work phase (MEGAVIBE_PHASE=1, megavibe-observer). When the kind of work changes (research, spec, build, review, done) the main thread runs `megavibe phase <phase>` (an older launcher without that subcommand: `bash "${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/phase.sh" <phase>`), and `chat` when it ends: a viewer reads the one file and never expires it. Hooks set `chat` at session start and remove the file at its end; a failure is ignored. Subagents do not call it.' ;;
  SessionEnd) D="${MEGAVIBE_HOME:-$HOME/.megavibe}/phase"; [ -L "$D" ] || rm -f "$D/$SID" 2>/dev/null ;;
esac
exit 0
