#!/bin/bash
# /bin/bash tests/compact-window.test.sh — the auto-compact window: compact-window.sh,
# the launcher's full-window default and notice, and the hooks' percentages.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/compact-window.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; [ -n "${OUT:-}" ] && printf '  output: %s\n' "$OUT"; fi; }
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW MEGAVIBE_AUTOCOMPACT_FLAG MEGAVIBE_COMPACT_EXPORTED MEGAVIBE_FULL_WINDOW \
  MEGAVIBE_CLOSEOUT_SOFT_PCT MEGAVIBE_CLOSEOUT_HARD_PCT MEGAVIBE_CLOSEOUT_REMIND_EVERY 2>/dev/null
export HOME="$T/home" MEGAVIBE_MANAGED_SETTINGS_FILE="$T/managed-settings.json" MEGAVIBE_WATCHER=0
P="$T/p"
HELPER="$REPO/template/.claude/hooks/compact-window.sh"

reset() {
  rm -rf "$P" "$HOME" "$MEGAVIBE_MANAGED_SETTINGS_FILE"
  mkdir -p "$P/.agent/LOGS" "$P/.claude/hooks" "$HOME/.claude"
  cp "$REPO"/template/.claude/hooks/*.sh "$P/.claude/hooks/"
}
win() { (cd "$P" && /bin/bash "$HELPER" window "$@" | tr '\t' '|'); }  # /bin/bash: 3.2 on macOS

# --- compact-window.sh window ------------------------------------------------
reset
OUT=$(win 1000000 claude-opus-5-5)
check 'unset on a 1M window: auto, assumed 400K' '[ "$OUT" = "400000|auto|Claude Code'"'"'s default" ]'
OUT=$(win 200000 claude-opus-5-5)
check 'unset on a 200K window: the full window, known' '[ "$OUT" = "200000|full|Claude Code'"'"'s default" ]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000 win 1000000 x)
check 'variable 400000 on 1M' '[ "$OUT" = "400000|env|CLAUDE_CODE_AUTO_COMPACT_WINDOW" ]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1M win 1000000 x)
check 'variable 1M on 1M' '[ "$OUT" = "1000000|env|CLAUDE_CODE_AUTO_COMPACT_WINDOW" ]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 win 200000 x)
check 'variable 1M is capped at a 200K window' '[ "${OUT%%|*}" = 200000 ]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=banana win 1000000 x)
check 'an unusable variable is ignored, as Claude Code does' '[ "${OUT#*|}" = "auto|Claude Code'"'"'s default" ]'
OUT=$(MEGAVIBE_AUTOCOMPACT_FLAG=500 win 1000000 x)
check 'flag 500 means 500K' '[ "$OUT" = "500000|flag|--autocompact 500" ]'
printf '{"autoCompactWindow":533000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"},"claude-sonnet-5-5":{"autoCompactWindow":300000}}}' > "$HOME/.claude/settings.json"
OUT=$(win 1000000 'claude-opus-5-5[1m]')
check 'saved "auto" for the model: auto, assumed' '[ "${OUT%|*}" = "400000|auto" ]'
OUT=$(win 1000000 claude-sonnet-5-5-20260101)
check 'per-model window, dated id' '[ "$OUT" = "300000|settings|~/.claude/settings.json: modelSettings" ]'
OUT=$(win 1000000 claude-haiku-5-5)
check 'a model without an entry: the top-level key of that file' '[ "${OUT%|*}" = "533000|settings" ]'
printf '{"autoCompactWindow":533000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"}}}' > "$HOME/.claude/settings.json"
OUT=$(win 1000000)
check 'model unknown: any window set may apply, the smallest counts' '[ "${OUT%|*}" = "533000|settings" ]'
printf '{"autoCompactWindow":150000}' > "$HOME/.claude/settings.json"
printf '{"modelSettings":{"claude-sonnet-4-6":{"autoCompactWindow":"auto"}}}' > "$P/.claude/settings.json"
OUT=$(win 1000000 claude-opus-5-5)
check 'a file with only another model'"'"'s entry does not decide for this one' '[ "${OUT%|*}" = "150000|settings" ]'
rm "$P/.claude/settings.json"
printf '{"autoCompactWindow":1e30}' > "$HOME/.claude/settings.json"
OUT=$(win 1000000 x)
check 'a huge number is clamped, not an arithmetic error' '[ "${OUT%|*}" = "1000000|settings" ]'
rm "$HOME/.claude/settings.json"; mkdir -p "$T/cfg"
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":250000}}}' > "$T/cfg/settings.json"
OUT=$(CLAUDE_CONFIG_DIR="$T/cfg" win 1000000 claude-opus-5-5)
check 'user settings under CLAUDE_CONFIG_DIR' '[ "$OUT" = "250000|settings|$T/cfg/settings.json: modelSettings" ]'
rm -rf "$T/cfg"
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":300000}}}' > "$P/.claude/settings.json"
OUT=$(MEGAVIBE_SETTINGS_ARG='{"autoCompactWindow":250000}' win 1000000 claude-opus-5-5)
check '--settings JSON beats the project file' '[ "$OUT" = "250000|settings|--settings: autoCompactWindow" ]'
printf '{"autoCompactWindow":"1M"}' > "$T/cli.json"
OUT=$(MEGAVIBE_SETTINGS_ARG="$T/cli.json" win 1000000 claude-opus-5-5)
check '--settings file beats the project file' '[ "${OUT%|*}" = "1000000|settings" ]'
rm -f "$T/cli.json" "$P/.claude/settings.json"
printf '{"autoCompactWindow":250000}' > "$P/.claude/settings.json"
OUT=$(MEGAVIBE_SETTING_SOURCES=user win 1000000 claude-opus-5-5)
check '--setting-sources user leaves the project file out, as Claude Code does' '[ "${OUT%|*}" = "400000|auto" ]'
OUT=$(MEGAVIBE_SETTING_SOURCES="user, project" win 1000000 claude-opus-5-5)
check '--setting-sources "user, project" keeps it' '[ "${OUT%|*}" = "250000|settings" ]'
OUT=$(MEGAVIBE_SETTING_SOURCES= win 1000000 claude-opus-5-5)
check '--setting-sources "" leaves every file out' '[ "${OUT%|*}" = "400000|auto" ]'
OUT=$(MEGAVIBE_SETTING_SOURCES='$(x)' win 1000000 claude-opus-5-5)
check 'an unexpected --setting-sources value filters nothing' '[ "${OUT%|*}" = "250000|settings" ]'
rm -f "$P/.claude/settings.json"
printf '{"autoCompactWindow":533000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"},"claude-sonnet-5-5":{"autoCompactWindow":300000}}}' > "$HOME/.claude/settings.json"
OUT=$(win 1000000 claude-haiku-5-5)
check 'no entry for the model: the top-level key' '[ "$OUT" = "533000|settings|~/.claude/settings.json: autoCompactWindow" ]'
OUT=$(win 1000000)
check 'model unknown: the smallest window set' '[ "${OUT%%|*}" = 300000 ]'
printf '{"autoCompactWindow":1000000}' > "$P/.claude/settings.json"
OUT=$(win 1000000 claude-sonnet-5-5)
check 'a higher-precedence file decides' '[ "$OUT" = "1000000|settings|.claude/settings.json: autoCompactWindow" ]'
printf '{"modelSettings":{"claude-sonnet-5-5":{"autoCompactWindow":250000}}}' > "$MEGAVIBE_MANAGED_SETTINGS_FILE"
OUT=$(win 1000000 claude-sonnet-5-5)
check 'managed settings decide first' '[ "${OUT%%|*}" = 250000 ]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 win 1000000 claude-sonnet-5-5)
check 'the variable beats every file' '[ "${OUT%%|*}" = 1000000 ]'

# --- hooks: percentages against the real compaction point ---------------------
SESSION=0123456789abcdef
tokens() { printf '{"type":"assistant","message":{"usage":{"input_tokens":%s}}}\n' "$1" > "$P/transcript.jsonl"; echo 1000000 > "$P/.agent/LOGS/.ctx-size.${SESSION:0:12}"; }
hook() { # hook <script> <event>
  (cd "$P" && printf '{"hook_event_name":"%s","tool_name":"Bash","session_id":"%s","transcript_path":"%s","tool_input":{"command":"true"},"tool_response":{}}' \
    "$2" "$SESSION" "$P/transcript.jsonl" | /bin/bash ".claude/hooks/$1" 2>/dev/null)
}
# Close-out: 85/95 percent of where compaction happens.
reset; tokens 350000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000 hook compaction-autopilot.sh PostToolUse)
check 'close-out, 1M window compacting at 400K: fires at 95% of ~367K' '[[ "$OUT" == *"Context is at 95% of ~367K, where this session auto-compacts (CLAUDE_CODE_AUTO_COMPACT_WINDOW)"* ]]'
reset; tokens 350000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 hook compaction-autopilot.sh PostToolUse)
check 'close-out, full 1M window: 350K is 36%, silent' '[ -z "$OUT" ]'
reset; tokens 830000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 hook compaction-autopilot.sh PostToolUse)
check 'close-out, full 1M window: 830K is 85% of ~967K' '[[ "$OUT" == *"Context is at 85% of ~967K"* ]]'
reset; tokens 350000
OUT=$(hook compaction-autopilot.sh PostToolUse)
check 'close-out, window unset: fires and says the point is assumed' '[[ "$OUT" == *"Context is at 95% of ~367K, the point where Claude Code'"'"'s auto window is assumed to compact"* ]]'
reset; tokens 350000
OUT=$(hook compaction-autopilot.sh Stop)
check 'hard close-out at 95% of an assumed 400K window blocks the Stop' '[ "$(printf "%s" "$OUT" | jq -r .decision)" = block ] && [[ "$(printf "%s" "$OUT" | jq -r .reason)" == "Context is at 95% of ~367K, the point where Claude Code'"'"'s auto window is assumed to compact"* ]]'
OUT=$(hook compaction-autopilot.sh Stop)
check 'the hard close-out blocks once per session' '[ -z "$OUT" ]'
reset; tokens 260000
printf '{"autoCompactWindow":300000}' > "$HOME/.claude/settings.json"
OUT=$(hook compaction-autopilot.sh PostToolUse)
check 'close-out, a user window of 300K in settings: 97% of ~267K, named' '[[ "$OUT" == *"Context is at 97% of ~267K, where this session auto-compacts (~/.claude/settings.json: autoCompactWindow)"* ]]'
reset; tokens 330000; rm "$P/.claude/hooks/compact-window.sh"
OUT=$(hook compaction-autopilot.sh PostToolUse)
check 'close-out without the helper: Claude Code'"'"'s default assumed on 1M (early, not late), and says so' '[[ "$OUT" == *"Context is at 89% of ~367K, an assumption (the window in force could not be read"* ]]'
reset; tokens 830000; rm "$P/.claude/hooks/compact-window.sh"
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 hook compaction-autopilot.sh PostToolUse)
check 'close-out without the helper: the variable still counts' '[[ "$OUT" == *"Context is at 85% of ~967K, an assumption"* ]]'
# Tier nudges: 50/75/90 percent of where compaction happens.
reset; tokens 300000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000 hook log-tool-event.sh PostToolUse)
check 'tiers, 1M window compacting at 400K: tier at 300K, runway to ~367K' '[[ "$OUT" == *"Context ~300K"*"~67K to auto-compact at ~367K"* ]] && [[ "$OUT" != *"assumed"* ]]'
reset; tokens 300000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 hook log-tool-event.sh PostToolUse)
check 'tiers, full 1M window: 300K is under the first tier' '[[ "$OUT" != *"Context ~300K"* ]]'
reset; tokens 600000
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 hook log-tool-event.sh PostToolUse)
check 'tiers, full 1M window: 600K is past half of ~967K' '[[ "$OUT" == *"Context ~600K"*"~367K to auto-compact at ~967K"* ]]'
reset; tokens 300000
OUT=$(hook log-tool-event.sh PostToolUse)
check 'tiers, window unset: nudges and marks the point as assumed' '[[ "$OUT" == *"Context ~300K"*"auto-compact at ~367K (assumed: Claude Code'"'"'s auto window"* ]]'

# --- status line ------------------------------------------------------------
sl() { (cd "$P" && printf '{"session_id":"%s","model":{"id":"claude-opus-5-5","display_name":"Opus"},"context_window":{"context_window_size":1000000,"used_percentage":30,"current_usage":{"input_tokens":300000}}}' "$SESSION" \
  | MEGAVIBE_HOME="$T/mvh" /bin/bash "$REPO/template/statusline.sh" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'); }
mkdir -p "$T/mvh/template/.claude/hooks"
ln -sf "$HELPER" "$T/mvh/template/.claude/hooks/compact-window.sh"
reset
printf '#!/bin/bash\ntouch "%s/project-helper-ran"\n' "$T" > "$P/.claude/hooks/compact-window.sh"
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000 sl)
check 'status line never runs a helper shipped inside the project' '[ ! -e "$T/project-helper-ran" ]'
check 'status line, 1M window compacting at 400K: 81% of the point, shown' '[[ "$OUT" == *" 81% →367K"* ]]'
OUT=$(CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 sl)
check 'status line, full 1M window: 31%, no point label' '[[ "$OUT" == *" 31%"* && "$OUT" != *"→"* ]]'
OUT=$(sl)
check 'status line, window unset: the assumed point carries a question mark' '[[ "$OUT" == *" 81% →367K?"* ]]'
check 'status line caches the model id for the hooks' '[ "$(cat "$P/.agent/LOGS/.model-id.${SESSION:0:12}")" = claude-opus-5-5 ]'

# --- launcher: full window by default, a visible notice for a user's window ---
sed -n '/^compact_window_setup() {/,/^}/p' "$REPO/megavibe" > "$T/fn.sh"
check 'launcher function extracted' '[ -s "$T/fn.sh" ]'
launch() { # launch [VAR=value ...] -- [claude args]: run the setup in a clean strict shell
  local envs=() ; while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  (cd "$P" && env -i PATH="$PATH" HOME="$HOME" MEGAVIBE_HOME="$T/mvh" MEGAVIBE_MANAGED_SETTINGS_FILE="$MEGAVIBE_MANAGED_SETTINGS_FILE" ${envs[@]+"${envs[@]}"} \
    bash -c 'set -euo pipefail; SCRIPT_DIR="$1"; shift; BOLD="B<" YELLOW="Y<" DIM="D<" RESET=">"; source "$0"; compact_window_setup "$@"
      printf "line=%s\nvar=%s\nmark=%s\nflag=%s\n" "$COMPACT_LINE" "${CLAUDE_CODE_AUTO_COMPACT_WINDOW-unset}" "${MEGAVIBE_COMPACT_EXPORTED-unset}" "${MEGAVIBE_AUTOCOMPACT_FLAG-unset}"' \
    "$T/fn.sh" "$REPO" "$@")
}
reset
OUT=$(launch --)
check 'clean settings: exports the full window, says so' '[[ "$OUT" == *"var=1000000"* && "$OUT" == *"mark=1000000"* && "$OUT" == *"the model'"'"'s full window"* && "$OUT" == *"MEGAVIBE_FULL_WINDOW=0 opts out"* ]]'
check 'clean settings: no warning' '[[ "$OUT" != *"⚠"* ]]'
printf '{"autoCompactWindow":533000}' > "$HOME/.claude/settings.json"
OUT=$(launch --)
check 'a settings cap: nothing exported' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"mark=unset"* ]]'
check 'a settings cap: a visible (not dim) notice naming file, value, cost and the fix' '[[ "$OUT" == *"line=Y<⚠ Auto-compact: autoCompactWindow=533000 in ~/.claude/settings.json (a value older megavibe versions used) makes sessions compact at about 500K tokens instead of near the model'"'"'s limit"*"remove that key"*"MEGAVIBE_FULL_WINDOW=0"* ]]'
OUT=$(launch MEGAVIBE_FULL_WINDOW=0 --)
check 'opt-out: nothing exported, no warning' '[[ "$OUT" == *"var=unset"* && "$OUT" == "line=D<"* && "$OUT" != *"⚠"* ]]'
rm "$HOME/.claude/settings.json"
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000 --)
check 'the variable preset below 1M: kept, notice names it' '[[ "$OUT" == *"var=300000"* && "$OUT" == *"mark=unset"* && "$OUT" == *"⚠ Auto-compact: CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000 in the environment makes sessions compact at about 267K"* ]]'
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=auto --)
check 'an unusable variable is replaced by the full window, and the line says so' '[[ "$OUT" == *"var=1000000"* && "$OUT" == *"replaces the unusable value \"auto\""* ]]'
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW= --)
check 'an empty variable is replaced by the full window' '[[ "$OUT" == *"var=1000000"* ]]'
printf '{"modelSettings":{"\\u001b[2Jx\\\\y":{"autoCompactWindow":300000}}}' > "$P/.claude/settings.json"
OUT=$(launch --)
check 'settings text reaches the terminal without control characters' '[[ "$OUT" != *$'"'"'\033'"'"'* && "$OUT" == *"autoCompactWindow=300000 for [2Jxy under \"modelSettings\" in .claude/settings.json"* ]]'
printf '{}' > "$P/.claude/settings.json"
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 --)
check 'the variable preset at 1M by the user: kept, no warning' '[[ "$OUT" == *"var=1000000"* && "$OUT" == *"mark=unset"* && "$OUT" != *"⚠"* ]]'
printf '{"autoCompactWindow":400000}' > "$P/.claude/settings.json"
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 MEGAVIBE_COMPACT_EXPORTED=1000000 --)
check 'our own earlier export is not mistaken for the user'"'"'s: decided afresh' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"autoCompactWindow=400000 in .claude/settings.json"* ]]'
rm "$P/.claude/settings.json"
OUT=$(launch -- --autocompact 500k)
check '--autocompact: nothing exported, the value passed on for the hooks' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"flag=500k"* && "$OUT" != *"⚠"* ]]'
OUT=$(launch -- --model opus --autocompact=300k)
check '--autocompact=VALUE form' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"flag=300k"* ]]'
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"}}}' > "$HOME/.claude/settings.json"
OUT=$(launch --)
check 'a saved "auto": overridden by the full window, and the line says so' '[[ "$OUT" == *"var=1000000"* && "$OUT" == *"overrides the \"auto\" saved in ~/.claude/settings.json"* ]]'
printf '{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"250000"}}' > "$P/.claude/settings.local.json"
OUT=$(launch --)
check 'a settings "env" block cap: notice, nothing exported' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"⚠ Auto-compact: CLAUDE_CODE_AUTO_COMPACT_WINDOW=250000 in the \"env\" block of .claude/settings.local.json"* ]]'
printf '{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"1000000"}}' > "$P/.claude/settings.local.json"
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000 --)
check 'an "env" block beats the shell variable, as in Claude Code' '[[ "$OUT" == *"line=D<Auto-compact: CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 in the \"env\" block"* && "$OUT" != *"⚠"* ]]'
rm -f "$P/.claude/settings.local.json"
printf '{"autoCompactWindow":300000}' > "$P/.claude/settings.json"
OUT=$(launch CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000 --)
check 'the variable at 1M beats a settings cap: no warning about the cap' '[[ "$OUT" == *"var=1000000"* && "$OUT" == "line=D<"* && "$OUT" != *"⚠"* ]]'
rm -f "$P/.claude/settings.json"
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"},"claude-sonnet-5-5":{"autoCompactWindow":"auto"}}}' > "$HOME/.claude/settings.json"
OUT=$(launch --)
check 'what the 400K prompt'"'"'s "Apply" saves ("auto" per model) is no window of the user'"'"'s: the full window is set' '[[ "$OUT" == *"var=1000000"* && "$OUT" == *"overrides the \"auto\" saved in ~/.claude/settings.json"* && "$OUT" != *"⚠"* ]]'
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":1000000},"claude-sonnet-5-5":{"autoCompactWindow":1000000}}}' > "$HOME/.claude/settings.json"
OUT=$(launch --)
check 'what its "Keep" saves (1000000 per model) blocks nothing' '[[ "$OUT" == *"var=1000000"* && "$OUT" != *"⚠"* ]]'
printf '{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"},"claude-sonnet-4-6":{"autoCompactWindow":150000}}}' > "$HOME/.claude/settings.json"
OUT=$(launch -- --model claude-opus-5-5)
check 'a cap set for another model: kept; the notice says it may not apply here, blocks the default, and how to remove it' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"⚠ Auto-compact: autoCompactWindow=150000 for claude-sonnet-4-6 under \"modelSettings\" in ~/.claude/settings.json compacts claude-sonnet-4-6 sessions at about 117K tokens. It may not apply to this session'"'"'s model, but megavibe never overrides a window you set"*"For the full window, remove that entry"* ]]'
printf '{"autoCompactWindow":533000,"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":"auto"}}}' > "$HOME/.claude/settings.json"
OUT=$(launch -- --model claude-opus-5-5)
check 'a top-level number beside a per-model "auto" is never overridden' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"⚠ Auto-compact: autoCompactWindow=533000 in ~/.claude/settings.json"* ]]'
printf '{"autoCompactWindow":150000}' > "$HOME/.claude/settings.json"
printf '{"modelSettings":{"claude-sonnet-4-6":{"autoCompactWindow":"auto"}}}' > "$P/.claude/settings.json"
OUT=$(launch --)
check 'a lower file'"'"'s cap is not hidden by another model'"'"'s "auto" above it' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"autoCompactWindow=150000 in ~/.claude/settings.json"* ]]'
rm -f "$HOME/.claude/settings.json" "$P/.claude/settings.json"
OUT=$(launch -- --settings '{"autoCompactWindow":250000}')
check 'a --settings JSON window is the user'"'"'s: kept, named' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"⚠ Auto-compact: autoCompactWindow=250000 in --settings"* ]]'
printf '{"autoCompactWindow":250000}' > "$P/cli.json"
OUT=$(launch -- --settings=cli.json)
check 'a --settings file window is the user'"'"'s: kept, named by its path' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"autoCompactWindow=250000 in $P/cli.json"* ]]'
rm -f "$P/cli.json"; mkdir -p "$T/cfg"; printf '{"autoCompactWindow":250000}' > "$T/cfg/settings.json"
OUT=$(launch CLAUDE_CONFIG_DIR="$T/cfg" --)
check 'a window in the CLAUDE_CONFIG_DIR user settings: kept, named' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"autoCompactWindow=250000 in $T/cfg/settings.json"* ]]'
rm -rf "$T/cfg"
rm -f "$P/.claude/settings.local.json" "$HOME/.claude/settings.json"
OUT=$(cd "$P" && env -i PATH="$PATH" HOME="$HOME" MEGAVIBE_HOME=/nonexistent bash -c 'set -euo pipefail; SCRIPT_DIR=/nonexistent; BOLD= YELLOW= DIM= RESET=; source "$0"; compact_window_setup; printf "line=%s\nvar=%s\n" "$COMPACT_LINE" "${CLAUDE_CODE_AUTO_COMPACT_WINDOW-unset}"' "$T/fn.sh")
check 'helper missing: exports nothing, warns' '[[ "$OUT" == *"var=unset"* && "$OUT" == *"⚠ Auto-compact: megavibe cannot check"* ]]'

# A restart starts a new launcher with --resume and the carried arguments; the
# exported environment is inherited, as through exec. Same window before and after.
restart() { # restart [VAR=value ...] -- [claude args]: prints first|restart|uncarried
  local envs=() ; while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  (cd "$P" && env -i PATH="$PATH" HOME="$HOME" MEGAVIBE_HOME="$T/mvh" MEGAVIBE_MANAGED_SETTINGS_FILE="$MEGAVIBE_MANAGED_SETTINGS_FILE" ${envs[@]+"${envs[@]}"} \
    bash -c 'set -euo pipefail; SCRIPT_DIR="$1"; H="$1/template/.claude/hooks/compact-window.sh"; shift; BOLD= YELLOW= DIM= RESET=; source "$0"
      st() { printf "%s %s" "${CLAUDE_CODE_AUTO_COMPACT_WINDOW-unset}" "$(bash "$H" window 1000000 claude-opus-5-5 | cut -f1-2 | tr "\t" " ")"; }
      compact_window_setup "$@"; a=$(st)
      compact_window_setup --resume 0000-sid ${COMPACT_CARRY_ARGS[@]+"${COMPACT_CARRY_ARGS[@]}"}; b=$(st)
      compact_window_setup --resume 0000-sid; c=$(st)
      printf "%s|%s|%s\n" "$a" "$b" "$c"' \
    "$T/fn.sh" "$REPO" "$@")
}
same() { local a=${OUT%%|*} b=${OUT#*|}; b=${b%%|*}; [ "$a" = "$b" ] && [ "$a" = "$1" ]; }
printf '{"autoCompactWindow":1000000}' > "$P/.claude/settings.json"
printf '{"autoCompactWindow":150000}' > "$HOME/.claude/settings.json"
OUT=$(restart -- --autocompact 1M)
check 'a restart keeps --autocompact' 'same "unset 1000000 flag"'
OUT=$(restart -- --settings '{"autoCompactWindow":1000000}')
check 'a restart keeps --settings JSON' 'same "unset 1000000 settings"'
printf '{"autoCompactWindow":250000}' > "$P/cli.json"
OUT=$(restart -- --settings=cli.json)
check 'a restart keeps a relative --settings file (made absolute)' 'same "unset 250000 settings"'
rm -f "$P/cli.json"
rm -f "$HOME/.claude/settings.json"; printf '{"autoCompactWindow":150000}' > "$P/.claude/settings.json"
OUT=$(restart -- --setting-sources user)
check 'a restart keeps --setting-sources: the project file'"'"'s 150k stays out' 'same "1000000 1000000 env"'
check 'without carrying it, the restart would decide differently (the test can fail)' '[ "${OUT##*|}" = "unset 150000 settings" ]'
rm -f "$P/.claude/settings.json" "$HOME/.claude/settings.json"
check 'the restart arguments carry them' 'grep -q "RESTART_ARGS=(--resume \"\$restart_sid\" \${COMPACT_CARRY_ARGS\[@\]+" "$REPO/megavibe"'

r=$(awk '/^if \$IS_RESUME; then/{inr=1} inr && /compact_window_setup "\$@"/{s=NR} inr && /launch_claude /{print (s ? "setup-first" : "launch-first"); exit}' "$REPO/megavibe")
check 'a resumed session gets the window decision before claude starts' '[ "$r" = setup-first ]'
f=$(grep -n '^compact_window_setup() {' "$REPO/megavibe" | cut -d: -f1); r=$(grep -n '^if \$IS_RESUME; then' "$REPO/megavibe" | cut -d: -f1)
check 'the setup is defined before the resume branch uses it' '[ -n "$f" ] && [ -n "$r" ] && [ "$f" -lt "$r" ]'

printf 'compact-window: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
