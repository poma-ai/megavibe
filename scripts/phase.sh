#!/bin/bash
# megavibe phase <chat|research|spec|build|review|done> [session id]
# Records what kind of work this session is doing, for megavibe-observer's phase pill.
# File: $MEGAVIBE_HOME/phase/<session id>, one line `<epoch>\t<phase>`, 600 in a 700 directory, replaced atomically.
# The reader never expires it, so whoever ends a phase sets `chat` (`done` is terminal: finish-feature leaves it until the next phase or session end); SessionStart sets chat, SessionEnd removes the file
# (template/.claude/hooks/phase-state.sh). `chat` = reported, not working; no file = never reported.
# Opt-in: exits 0 and does nothing unless MEGAVIBE_PHASE=1 (env block of ~/.claude/settings.json or a project's settings.local.json).
# Session id defaults to $CLAUDE_CODE_SESSION_ID. Exit 2 on a bad phase or id, 1 when the file cannot be written.
set -euo pipefail
[ "${MEGAVIBE_PHASE:-}" = 1 ] || exit 0
PHASE="${1:-}"; SID="${2:-${CLAUDE_CODE_SESSION_ID:-}}"
case "$PHASE" in chat|research|spec|build|review|done) ;; *) echo "megavibe phase: phase must be chat|research|spec|build|review|done" >&2; exit 2 ;; esac
[[ $SID =~ ^[0-9A-Za-z-]{1,64}$ ]] || { echo "megavibe phase: session id missing or invalid (set CLAUDE_CODE_SESSION_ID or pass it)" >&2; exit 2; }
DIR="${MEGAVIBE_HOME:-$HOME/.megavibe}/phase"
umask 077
[ ! -L "$DIR" ] || { echo "megavibe phase: $DIR is a symlink, refusing" >&2; exit 1; }
mkdir -p "$DIR" && chmod 700 "$DIR"
[ ! -L "$DIR/$SID" ] || rm -f "$DIR/$SID"
TMP=$(mktemp "$DIR/.$SID.XXXXXX") || exit 1
printf '%s\t%s\n' "$(date +%s)" "$PHASE" > "$TMP" && chmod 600 "$TMP" && mv -f "$TMP" "$DIR/$SID" || { rm -f "$TMP"; exit 1; }
