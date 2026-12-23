#!/bin/bash
# The status line publishes each session's model, effort and context use to
# ~/.megavibe/sessions-state/<session id>.json for readers outside the session.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/session-state.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe"
mkdir -p "$HOME" "$T/proj"
cd "$T/proj"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
SID=0b6c1d2e-3f40-4a5b-8c6d-7e8f9a0b1c2d
F="$MEGAVIBE_HOME/sessions-state/$SID.json"
line() { printf '{"session_id":"%s","model":{"id":"%s","display_name":"X"},"effort":{"level":"%s"},"context_window":{"used_percentage":%s}}' "$SID" "$1" "$2" "$3" | bash "$REPO/template/statusline.sh" >/dev/null; }
line claude-opus-5-5 high 12
check 'state file written with model, effort and context use' 'jq -e --arg s "$SID" ".sid == \$s and .model == \"claude-opus-5-5\" and .effort == \"high\" and .context_pct == 12 and (.t | type) == \"number\" and (.pid | type) == \"number\" and .cwd != null" "$F" >/dev/null'
check 'owner-only file' '[ "$(stat -f %Lp "$F" 2>/dev/null || stat -c %a "$F")" = 600 ]'
t1=$(jq .t "$F")
jq '.t = 1' "$F" > "$F.x" && mv "$F.x" "$F"
line claude-opus-5-5 high 12
check 'an unchanged state is refreshed once its write is a minute old' '[ "$(jq .t "$F")" -gt 1 ]'
t2=$(jq .t "$F")
line claude-opus-5-5 high 12
check 'an unchanged state within the minute is not rewritten' '[ "$(jq .t "$F")" = "$t2" ]'
line claude-sonnet-5-5 medium 13
check 'a changed effort or model is written at once' 'jq -e ".model == \"claude-sonnet-5-5\" and .effort == \"medium\" and .context_pct == 13" "$F" >/dev/null'
rm -rf "$MEGAVIBE_HOME/sessions-state"
MEGAVIBE_SESSION_STATE=0 line claude-opus-5-5 high 1
check 'MEGAVIBE_SESSION_STATE=0 writes nothing' '[ ! -e "$MEGAVIBE_HOME/sessions-state" ]'
printf '{"session_id":"../evil","model":{"id":"m"}}' | bash "$REPO/template/statusline.sh" >/dev/null
check 'a session id that is not a plain id is ignored' '[ ! -e "$MEGAVIBE_HOME/sessions-state" ] && [ ! -e "$MEGAVIBE_HOME/evil.json" ]'
check 'nothing written outside ~/.megavibe (project untouched)' '[ -z "$(ls -A "$T/proj")" ]'
# busy/idle marker: UserPromptSubmit and Stop write it beside the state file (only in a megavibe project)
mkdir -p "$T/proj/.agent"
B="$MEGAVIBE_HOME/sessions-state/$SID.busy"
busy() { printf '{"hook_event_name":"%s","session_id":"%s"}' "$1" "$SID" | bash "$REPO/template/.claude/hooks/session-busy.sh"; }
busy UserPromptSubmit
check 'a prompt marks the session busy' '[ "$(cut -d" " -f1 "$B")" = busy ] && [ "$(cut -d" " -f2 "$B")" -gt 0 ]'
busy Stop
check 'the end of the turn marks it idle' '[ "$(cut -d" " -f1 "$B")" = idle ]'
big=$(head -c 70000 /dev/zero | tr '\0' x)
printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","prompt":"%s"}' "$SID" "$big" | bash "$REPO/template/.claude/hooks/session-busy.sh"
check 'a prompt longer than 64 KiB still marks the session busy' '[ "$(cut -d" " -f1 "$B")" = busy ]'
busy Stop
busy PreToolUse
check 'other events change nothing' '[ "$(cut -d" " -f1 "$B")" = idle ]'
rm -f "$B"; (cd "$T" && printf '{"hook_event_name":"Stop","session_id":"%s"}' "$SID" | bash "$REPO/template/.claude/hooks/session-busy.sh")
check 'outside a megavibe project nothing is written' '[ ! -e "$B" ]'
check 'the hook is registered on both events' 'jq -e "[.hooks.UserPromptSubmit[].hooks[].command, .hooks.Stop[].hooks[].command] | map(select(. == \".claude/hooks/session-busy.sh\")) | length == 2" "$REPO/template/.claude/settings.json" >/dev/null'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
