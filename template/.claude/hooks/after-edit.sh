#!/bin/bash
_hook_error() {
  local msg="after-edit.sh failed at line $1: $2"
  echo "$msg" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  jq -n --arg msg "$msg" '{systemMessage: $msg}' 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — run project-defined verification after file edits
# Triggered by: PostToolUse (Edit|Write)
# Runs .claude/verify.sh if it exists in the project. No-op otherwise.
#
# To enable: create .claude/verify.sh in your project with your lint/format/test commands.
# Example .claude/verify.sh:
#   #!/bin/bash
#   npx prettier --write "$1"   # $1 = the edited file path
#   npx eslint "$1"
#
# A ready-made example ships alongside this hook as .claude/verify.sh.example — it
# strips invisible/exotic Unicode from edited text files. Enable it with:
#   cp .claude/verify.sh.example .claude/verify.sh && chmod +x .claude/verify.sh

# Only act if this is a Megavibe-initialized project
[ -d ".agent" ] || exit 0

VERIFY_SCRIPT=".claude/verify.sh"

# Require jq for extracting the file path
command -v jq &>/dev/null || exit 0

INPUT=$(cat)
FILE_PATH=$(echo "$INPUT" | jq -r '.tool_input.file_path // empty')

# A deliverable written here whose name, title or text is about ANOTHER registered project
# (deliverables-index.sh check) gets one note per file per session. Silent with one project.
DI_HELPER="${HOME:-/nonexistent}/.megavibe/scripts/deliverables-index.sh"
DI_OUT=""
case "$FILE_PATH" in
  */megavibe-deliverables/*)
    if [ -f "$DI_HELPER" ] && command -v perl >/dev/null 2>&1; then
      DI_SID=$(printf '%s' "$INPUT" | jq -r '.session_id // "default"' | cut -c1-12)
      case "$DI_SID" in ''|.|..|*[!A-Za-z0-9._-]*) DI_SID=default ;; esac
      DI_SEEN=".agent/LOGS/.deliverables-warned.$DI_SID"
      if ! grep -Fxq -- "$FILE_PATH" "$DI_SEEN" 2>/dev/null; then
        # Own process group, killed whole after 3 s, so no grandchild keeps the pipe open.
        DI_OUT=$(perl -e '$p = fork // exit 0; if (!$p) { setpgrp(0, 0); exec @ARGV; exit 127 }
          $SIG{ALRM} = sub { kill "KILL", -$p; exit 124 }; alarm 3; waitpid($p, 0); exit($? >> 8)' \
          bash "$DI_HELPER" check "$FILE_PATH" 2>/dev/null | LC_ALL=C tr -d '\000-\011\013-\037\177' | head -c 2000) || DI_OUT=""
        if [ -n "$DI_OUT" ]; then
          { mkdir -p .agent/LOGS && [ ! -L "$DI_SEEN" ] && printf '%s\n' "$FILE_PATH" >> "$DI_SEEN"; } 2>/dev/null || true
        fi
      fi
    fi ;;
esac

di_note() {   # the note alone, when verify.sh has nothing to add
  [ -n "$DI_OUT" ] || return 0
  jq -n --arg ctx "$DI_OUT" --arg msg "megavibe: this deliverable may belong to another project" \
    '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}' 2>/dev/null || true
}

# No verify script = no-op
[ -x "$VERIFY_SCRIPT" ] || { di_note; exit 0; }

# A PostToolUse hook's plain stdout and its stderr on exit 0 reach neither the
# model nor, by default, the user, so a failing verify.sh used to go unseen.
# Its failure goes to the model as additionalContext (tail-capped well under
# the 10,000-character limit) and to the user as a one-line systemMessage.
if [ -n "$FILE_PATH" ]; then
  if ! VOUT=$("$VERIFY_SCRIPT" "$FILE_PATH" 2>&1); then
    VOUT=$(printf '%s' "$VOUT" | tail -c 4000)
    jq -n --arg ctx "${DI_OUT:+$DI_OUT

}verify.sh failed for ${FILE_PATH}. Fix this before moving on. Output (last 4000 bytes):
${VOUT}" --arg msg "megavibe: verify.sh failed for ${FILE_PATH}" \
      '{systemMessage: $msg, hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}' 2>/dev/null || true
  else
    di_note
  fi
fi
