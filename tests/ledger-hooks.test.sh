#!/bin/bash
# /bin/bash tests/ledger-hooks.test.sh
# Hooks in a project whose tasks and decisions live in a ledger folder, and the
# same hooks without one, whose texts must not change. Which ledger applies and
# what its items say is tested with scripts/ledger.py (tests/ledger.test.sh).
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOKS="$REPO/template/.claude/hooks"
TOOL="$REPO/scripts/ledger.py"
PY=$(python3 -c 'import sys; print(sys.executable)') || exit 2
T=$(mktemp -d "${TMPDIR:-/tmp}/ledger-hooks.XXXXXX") || exit 2
T=$(cd "${T:?}" && pwd -P) || exit 2
trap 'chmod -R u+rwX "${T:?}" 2>/dev/null; rm -rf "${T:?}"' EXIT
export HOME="$T/home"
MV="$HOME/.megavibe"
export MEGAVIBE_HOME="$MV"
# Nothing below may reach a real home.
case "$HOME|$MEGAVIBE_HOME" in "$T"/*"|$T"/*) ;; *) echo "HOME or MEGAVIBE_HOME is not in $T" >&2; exit 2 ;; esac
mkdir -p "$MV/scripts" "$T/bin"
ln -s "$REPO/template" "$MV/template"
export MEGAVIBE_WATCHER=0 CLAUDE_CODE_SESSION_ID="" CLAUDE_CODE_AUTO_COMPACT_WINDOW=400000
unset MEGAVIBE_LEDGER CLAUDE_CONFIG_DIR
for s in claude codex gemini poma-memory; do printf '#!/bin/bash\nexit 1\n' > "$T/bin/$s"; done
# The interpreter itself: a version manager's shim is slow and starts programs of its own.
printf '#!/bin/bash\necho python3 >> "%s/started"\nexec "%s" "$@"\n' "$T" "$PY" > "$T/bin/python3"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
PASS=0 FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }

SID="0123abcd-4567-89ef-0123-456789abcdef"
S12=${SID:0:12}
AREA="$HOME/area"; P="$AREA/proj"; L="$AREA/ledger"
CNT="$P/.agent/LOGS/.tool-call-counter.$S12"

stamp() { # stamp FILE SECONDS_AGO
  local t=$(( $(date +%s) - $2 )) s
  s=$(date -r "$t" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$t" +%Y%m%d%H%M.%S)
  touch -t "$s" "$1"
}
reset() { # a project with maintained .agent/ registers and no ledger
  rm -rf "${AREA:?}"; mkdir -p "$P/.agent/events" "$P/.agent/LOGS" "$P/.agent/sessions/$SID"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "line $i"; done | tee "$P/.agent/FULL_CONTEXT.md" "$P/.agent/LESSONS.md" > "$P/.agent/DECISIONS.md"
  printf '| 1 | a | pending |\n| 2 | b | in progress |\n| 3 | c | done |\n' > "$P/.agent/TASKS.md"
  for f in FULL_CONTEXT LESSONS DECISIONS TASKS; do stamp "$P/.agent/$f.md" 7200; done
}
item() { # item ID STATE [SECONDS_AGO]
  printf '{"id":"%s","kind":"task","title":"t","state":"%s","owner":"","detail":"","choices":[],"suggestion":"","answer":null,"earlier_answers":[],"links":[],"tags":[],"repos":[],"log":[]}\n' "$1" "$2" > "$L/$1.json"
  stamp "$L/$1.json" "${3:-7200}"
}
mk() { mkdir -p "$1/ledger"; echo '{"level":"x"}' > "$1/ledger/ledger.json"; }
ledger() { mk "$AREA"; stamp "$L/ledger.json" 7200; item 1 open; }
age_items() { find "$L/" -type f -exec touch -t 202001010000 {} +; }
count() { echo "$1" > "$CNT"; stamp "$CNT" 60; }
tool() { # tool NAME FILE_PATH -> model-facing text of log-tool-event.sh
  (cd "$P" && jq -nc --arg s "$SID" --arg n "$1" --arg f "${2:-}" --arg t "$T/transcript.jsonl" \
    '{session_id:$s,transcript_path:$t,hook_event_name:"PostToolUse",tool_name:$n,tool_input:{file_path:$f},tool_response:{}}' \
    | /bin/bash "$HOOKS/log-tool-event.sh" 2>/dev/null) | jq -r '.hookSpecificOutput.additionalContext // empty'
}
tokens() { printf '{"type":"assistant","message":{"usage":{"input_tokens":%s}}}\n' "$1" > "$T/transcript.jsonl"; echo 1000000 > "$P/.agent/LOGS/.ctx-size.$S12"; }
notokens() { rm -f "${T:?}/transcript.jsonl"; }
autopilot() { (cd "$P" && printf '{"hook_event_name":"PostToolUse","session_id":"%s","transcript_path":"%s"}' "$SID" "$T/transcript.jsonl" | /bin/bash "$HOOKS/compaction-autopilot.sh" 2>/dev/null) | jq -r '.hookSpecificOutput.additionalContext // empty'; }
start() { (cd "$P" && printf '{"session_id":"%s","source":"startup"}' "$SID" | /bin/bash "$HOOKS/on-session-start.sh" 2>/dev/null) | jq -r '.hookSpecificOutput.additionalContext // empty'; }
ready() { (cd "$P" && /bin/bash "$HOOKS/compact-readiness.sh" --session "$SID" 2>&1); }
precompact() { (cd "$P" && printf '{"session_id":"%s","transcript_path":"/x/%s.jsonl","trigger":"auto"}' "$SID" "$SID" | /bin/bash "$HOOKS/on-pre-compact.sh" 2>/dev/null); }
oncompact() { (cd "$P" && printf '{"session_id":"%s","transcript_path":"/x/%s.jsonl","source":"compact"}' "$SID" "$SID" | /bin/bash "$HOOKS/on-compact.sh" 2>/dev/null) | jq -r '.hookSpecificOutput.additionalContext // empty'; }
orient() { cat "$P/.agent/LOGS/rehydration-instructions.$S12.md"; }
found() { (cd "${1:-$P}" && . "$HOOKS/ledger-path.sh" 2>&1 && ledger_find && echo "$LEDGER_DIR"); }
counts() { (cd "$P" && . "$HOOKS/ledger-path.sh" && ledger_find && ledger_counts) 2>/dev/null; }
# ledger_maybe alone, with no program on PATH: any it tried to start would show on stderr.
maybe() { (cd "$1" && PATH="$T/none" /bin/bash -c '. "$1"; if ledger_maybe; then echo yes; else echo no; fi' x "$HOOKS/ledger-path.sh" 2>&1); }
wc_write() { echo wc > "$P/.agent/sessions/$SID/WORKING_CONTEXT.md"; stamp "$P/.agent/sessions/$SID/WORKING_CONTEXT.md" "$1"; }
# The launcher's own lines, cut out of the script and run under its shell options.
awk '/^case "\$POMA_STATE" in/ { p = 1 } /^# Launch claude \(foreground/ { p = 0 } p' "$REPO/megavibe" > "$T/launcher-lines.sh"
launch() { (cd "$P" && /bin/bash -c 'set -euo pipefail; POMA_STATE=ok MEGAVIBE_HOME="$1" YELLOW= DIM= BOLD= RESET=; . "$2"; echo "${LEDGER_DIR:-}${LEDGER_UNCHECKED:-}reached-the-end"' x "$MEGAVIBE_HOME" "$T/launcher-lines.sh" 2>&1); }

# A ledger.py stand-in: `where` names $L, `counts` does what the case needs.
fake() { # fake NAME COUNTS-CODE -> a MEGAVIBE_HOME
  mkdir -p "$T/$1/scripts"; ln -sfn "$REPO/template" "$T/$1/template"
  printf 'import sys, time\nif "where" in sys.argv:\n    print("%s")\nelse:\n    %s\n' "$L" "$2" > "$T/$1/scripts/ledger.py"
}

# --- 1. Without a ledger: the texts of old, and no program started ---------------
OLD8='⚠️ 8 tool calls since last .agent/ update. Record current state now: .claude/hooks/agent-log.sh append (never edit FULL_CONTEXT.md, it is rendered), plus DECISIONS.md and TASKS.md where they changed.'
OLD20='⚠️ 20 tool calls without .agent/ update. Context files are going stale — record state now (agent-log.sh append, DECISIONS.md, TASKS.md) or rehydration will have nothing to work with.'
CLOSE_OLD='1. Append the decisions of this session to .agent/DECISIONS.md — each with the
   reasoning, so nobody re-derives it. Not a list of what changed.
2. Update .agent/TASKS.md with open tasks, owners and blockers.
3. Write one close-out summary'
PRE_OLD='event log .agent/events/ (rendered in .agent/FULL_CONTEXT.md); .agent/DECISIONS.md; .agent/TASKS.md.'
START_OLD='There are 2 open task(s) from previous work. Use `/catchup` to review them, or start your new task — project knowledge is loaded below.'
LAUNCH_OLD="
  2 open task(s) from previous work.
  /catchup    — review what's pending (quick, no AI calls)
  /rehydrate  — full AI-powered context recovery

reached-the-end"
old_texts() { # old_texts WHEN
  notokens
  count 7; check "$1: the text at 8 calls is unchanged" '[ "$(tool Bash)" = "$OLD8" ]'
  count 19; check "$1: the repeat text is unchanged" '[ "$(tool Bash)" = "$OLD20" ]'
  tokens 200000; check "$1: tier 1 is unchanged" '[[ "$(tool Read)" == *"then continue working. Keep decisions, tasks and lessons current. Do not pause"* ]]'
  tokens 350000; check "$1: tier 3 is unchanged" '[[ "$(tool Read)" == *"Save a close-out now: decisions with reasons in .agent/DECISIONS.md, tasks with owners and blockers in .agent/TASKS.md, a summary via .claude/hooks/agent-log.sh append, then touch"* ]]'
  check "$1: the close-out is unchanged" '[[ "$(autopilot)" == *"$CLOSE_OLD"* ]]'
  notokens
  check "$1: the open-task line is unchanged" '[[ "$(start)" == *"$START_OLD"* ]]'
  check "$1: the launcher lines are unchanged" '[ "$(launch)" = "$LAUNCH_OLD" ]'
  wc_write 600; PRE=$(precompact); MSG=$(oncompact)
  check "$1: the preservation paths are unchanged" '[[ "$PRE" == *"$PRE_OLD"*"working context fresh."* ]]'
  check "$1: no mention of a ledger after a compaction" '[[ "$MSG" == *optional* && "$MSG" != *[Ll]edger* && "$(orient)" != *[Ll]edger* ]]'
}
reset; : > "$T/started"
old_texts "no ledger"
check "no ledger: python3 ran for the readiness reports only" '[ "$(grep -c . "$T/started")" -le 2 ]'
: > "$T/started"; count 3; tool Bash >/dev/null; autopilot >/dev/null; launch >/dev/null
check "no ledger: a tool call and the launcher start no python3" '[ ! -s "$T/started" ]'
: > "$T/started"; ready >/dev/null
check "no ledger: readiness starts its own python3 only" '[ "$(grep -c . "$T/started")" -eq 1 ]'
rm "${P:?}/.agent/DECISIONS.md" "${P:?}/.agent/TASKS.md"
OUT=$(ready); check "no ledger: missing registers are findings" '[[ "$OUT" == *"NOT READY"*"DECISIONS.md is missing"*"TASKS.md is missing"* ]]'
reset; mk "$AREA"; old_texts "MEGAVIBE_HOME without ledger.py"
echo '| 3 | c | done |' > "$P/.agent/TASKS.md"
check "MEGAVIBE_HOME without ledger.py: the launcher says all complete, as before" '[[ "$(launch)" == *"All tasks complete. Ready for a new task."* ]]'
mkdir -p "$T/alone" "$T/nohome/.megavibe"; cp "$HOOKS/log-tool-event.sh" "$T/alone/"; reset; mk "$AREA"; count 7
check "a hook without the helper anywhere: old text" '[ "$(HOME="$T/nohome" HOOKS="$T/alone" tool Bash)" = "$OLD8" ]'

# --- 2. The quick look: could there be a ledger? -----------------------------------
reset
check "maybe: no" '[ "$(maybe "$P")" = no ]'
mkdir "$L"; check "maybe: any folder of that name" '[ "$(maybe "$P")" = yes ]'
check "maybe: MEGAVIBE_LEDGER=0 says no" '[ "$(MEGAVIBE_LEDGER=0 maybe "$P")" = no ]'
rmdir "${L:?}"; ln -s "$T/none" "$L"; check "maybe: a dangling link" '[ "$(maybe "$P")" = yes ]'; rm "${L:?}"
check "maybe: an absolute MEGAVIBE_LEDGER says yes" '[ "$(MEGAVIBE_LEDGER=/none maybe "$P")" = yes ]'
check "maybe: a relative one says nothing" '[ "$(MEGAVIBE_LEDGER=none maybe "$P")" = no ]'
mkdir "$T/ledger"; check "maybe: nothing above HOME" '[ "$(maybe "$P")" = no ]'; rmdir "${T:?}/ledger"

# A world of folders. For each one the hooks must find what the tool finds.
W="$HOME/world"; G="$W/main/.git/worktrees"
mkdir -p "$W/main/sub/deep" "$W/main/a/b/c/d/e/f/g/h/i" "$W/main/.work/in/sub" "$G/wt" "$G/rel" "$G/in" "$G/bare" \
  "$W/wt/sub/deep" "$W/wt/only-here/x" "$W/wt/module/m" "$W/wt/nested/.git" "$W/wt/nested/n" "$W/rel/sub" "$W/plain/x" \
  "$W/gone/x" "$W/real/project/x" "$W/alias" "$W/bare/sub" "$W/bare-main/sub" "$W/bare-main/.git/worktrees/bare"
mk "$W/main"; mk "$W/main/sub"; mk "$W/wt"; mk "$W/rel"; mk "$W/plain"; mk "$W/gone"; mk "$W/real"; mk "$W/alias"; mk "$W/wt/module"
echo '{}' > "$W/rel/ledger/ledger.json"
mkdir "$W/main/a/ledger"; ln -s "$W/none" "$W/main/a/b/ledger"
echo "gitdir: $G/wt" > "$W/wt/.git"
echo "gitdir: ../main/.git/worktrees/rel" > "$W/rel/.git"
printf 'gitdir: %s/in\n\n' "$G" > "$W/main/.work/in/.git"
echo "gitdir: ../../main/.git/modules/module" > "$W/wt/module/.git"
echo "gitdir: $W/nowhere/.git/worktrees/gone" > "$W/gone/.git"
echo "gitdir: $W/bare-main/.git/worktrees/bare" > "$W/bare/.git"
mk "$W/bare-main/sub"
ln -s "$W/real/project" "$W/alias/project"; ln -s "$W/wt/sub" "$W/alias/wt-sub"; ln -s "$W/real" "$W/main/linked"; mkdir -p "$W/wt/linked/project"
mkdir -p "$W/main-pkg/pkg/lib" "$W/main-pkg/.git/worktrees/p" "$W/wt-pkg/pkg/lib" "$W/wt-pkg/pkg/module/s" "$W/wt-pkg/pkg/nested/.git" "$W/wt-pkg/pkg/nested/s"
mk "$W/main-pkg/pkg"; echo "gitdir: $W/main-pkg/.git/worktrees/p" > "$W/wt-pkg/.git"; echo "gitdir: ../../../main-pkg/.git/modules/m" > "$W/wt-pkg/pkg/module/.git"
mk "$W/main/x"; mkdir -p "$W/far/off/y" "$W/wt/x/link/y"; ln -s "$W/far/off" "$W/main/x/link"
# The counterpart is a link: the folders above its target count. And one that is out of the eight-folder range.
mkdir -p "$W/lm/.git/worktrees/l" "$W/lw/pkg" "$W/else/deep"; mk "$W/else"; ln -s "$W/else/deep" "$W/lm/pkg"; echo "gitdir: $W/lm/.git/worktrees/l" > "$W/lw/.git"
E=1/2/3/4/5/6/7/8; mkdir -p "$W/em/.git/worktrees/e" "$W/em/$E" "$W/ew/$E"; mk "$W/em"; echo "gitdir: $W/em/.git/worktrees/e" > "$W/ew/.git"
check "maybe: above the target of a linked counterpart" '[ "$(maybe "$W/lw/pkg")" = yes ]'
check "maybe: the eighth folder in the main checkout, not the ninth" '[ "$(maybe "$W/ew/1/2/3/4/5/6/7")" = yes ] && [ "$(maybe "$W/ew/$E")" = no ]'
if command -v git >/dev/null 2>&1; then
  R="$W/repo"; git init -q "$R" && mk "$R" && git -C "$R" add ledger \
    && git -C "$R" -c user.name=t -c user.email=t@example.invalid commit -qm x && git -C "$R" worktree add -q "$W/repo-wt" 2>/dev/null
  check "git made a worktree with its own copy" '[ -f "$W/repo-wt/.git" ] && [ -f "$W/repo-wt/ledger/ledger.json" ]'
fi
check "maybe: a linked worktree without a copy, by its main checkout" 'mv "$W/repo-wt/ledger" "$W/kept" && [ "$(maybe "$W/repo-wt")" = yes ]; mv "$W/kept" "$W/repo-wt/ledger"'
check "maybe: a sub-folder's ledger in the main checkout" '[ "$(maybe "$W/bare/sub")" = yes ]'
check "maybe: a worktree without any" 'mv "$W/bare-main/sub/ledger" "$W/kept" && [ "$(maybe "$W/bare/sub")" = no ]; mv "$W/kept" "$W/bare-main/sub/ledger"'
check "the caller's folder stays as it was" '[ "$(cd "$W/alias/wt-sub" && . "$HOOKS/ledger-path.sh" && { ledger_find; echo "$PWD $(pwd -P)"; })" = "$W/alias/wt-sub $W/wt/sub" ]'

cp "$TOOL" "$MV/scripts/ledger.py"

N=0 HIT=0
while IFS= read -r d; do
  WANT=$(cd "$d" && "$PY" -I "$TOOL" where 2>/dev/null); GOT=$(found "$d"); N=$((N + 1)); [ -z "$WANT" ] || HIT=$((HIT + 1))
  check "agreement in ${d#"$W/"}: tool '${WANT#"$W/"}', hooks '${GOT#"$W/"}'" '[ "$GOT" = "$WANT" ]'
done < <(find "$W" -name .git -prune -o -name ledger -prune -o -type d -print; echo "$W/alias/project"; echo "$W/alias/wt-sub"; echo "$W/main/linked/project")
check "agreement was tested with and without a ledger ($HIT of $N)" '[ "$HIT" -gt 20 ] && [ "$HIT" -lt "$N" ]'
check "a linked worktree uses the main checkout's ledger" '[ "$(found "$W/wt")" = "$W/main/ledger" ]'
for d in pkg pkg/lib pkg/module/s pkg/nested/s; do
  check "a ledger only in the main checkout's pkg/ serves the worktree's $d" '[ "$(found "$W/wt-pkg/$d")" = "$W/main-pkg/pkg/ledger" ]'
done
check "a linked counterpart: the ledger above its target" '[ "$(found "$W/lw/pkg")" = "$W/else/ledger" ]'
check "and not the worktree's top" '[ -z "$(found "$W/wt-pkg")" ]'
check "MEGAVIBE_LEDGER=0 switches it off" '[ -z "$(MEGAVIBE_LEDGER=0 found "$W/wt")" ]'
check "an absolute MEGAVIBE_LEDGER wins" '[ "$(MEGAVIBE_LEDGER="$W/plain/ledger" found "$W/wt")" = "$W/plain/ledger" ]'
rm -rf "${W:?}"

# --- 3. log-tool-event and the close-out ---------------------------------------------
reset; ledger
count 7; OUT=$(tool Bash)
check "the text at 8 calls names it" '[[ "$OUT" == *"8 tool calls"*"$L"*"agent-log.sh append"* && "$OUT" != *TASKS.md* ]]'
count 19; OUT=$(tool Bash)
check "the repeat text names it" '[[ "$OUT" == *"20 tool calls"*"$L"*"agent-log.sh append"* && "$OUT" != *TASKS.md* ]]'
count 5; item 2.1 open 5; tool Bash >/dev/null
check "an item written after the counter resets it" '[ "$(cat "$CNT")" = 0 ]'
age_items; count 5
echo x > "$L/OPEN.md"; echo '{"level":"area"}' > "$L/ledger.json"; for f in .x .1 notes; do echo '{}' > "$L/$f.json"; done
tool Bash >/dev/null
check "OPEN.md, ledger.json, dot files and other names do not" '[ "$(cat "$CNT")" = 6 ]'
for t in Edit Write MultiEdit; do
  rm -f "${CNT:?}"; tool "$t" "$L/1.json" >/dev/null
  check "$t of an item counts as recording, also as the first call" '[ "$(cat "$CNT")" = 0 ]'
  count 5; tool "$t" "$L/2.1.json" >/dev/null
  check "$t of an item resets a running counter" '[ "$(cat "$CNT")" = 0 ]'
  count 5; tool "$t" "$L/OPEN.md" >/dev/null; check "$t of OPEN.md does not" '[ "$(cat "$CNT")" = 6 ]'
  count 5; tool "$t" "$P/1.json" >/dev/null; check "$t of a like-named file elsewhere does not" '[ "$(cat "$CNT")" = 6 ]'
done
count 5; tool Read "$L/1.json" >/dev/null; check "Read of an item does not" '[ "$(cat "$CNT")" = 5 ]'
count 7; item 3 open 5
check "MEGAVIBE_LEDGER=0: old text, and items do not count" '[ "$(MEGAVIBE_LEDGER=0 tool Bash)" = "$OLD8" ]'
age_items; echo '{}' > "$L/ledger.json"; count 7
check "an invalid ledger.json: old text" '[ "$(tool Bash)" = "$OLD8" ]'
rm -r "${L:?}"; mkdir "$T/elsewhere"; echo '{"level":"area"}' > "$T/elsewhere/ledger.json"; ln -s "$T/elsewhere" "$L"
count 5; item 4 open 5; tool Bash >/dev/null
check "an item in a symlinked ledger folder resets the counter" '[ "$(cat "$CNT")" = 0 ]'
age_items; count 5; item 5 open 5; mv "$L/5.json" "$T/five.json"; ln -s "$T/five.json" "$L/5.json"
check "a symlinked item is counted" '[ "$(counts)" = "2 0 0 0" ]'
tool Bash >/dev/null; check "and dated: a newer target resets the counter" '[ "$(cat "$CNT")" = 0 ]'
stamp "$T/five.json" 7200
age_items; count 7
check "a hook with only the installed helper finds it" '[[ "$(HOOKS="$T/alone" tool Bash)" == *"$L"* ]]'
reset; ledger; tokens 200000
check "tier 1 names it" '[[ "$(tool Read)" == *"$L"* ]]'
tokens 350000; OUT=$(tool Read)
check "tier 3 names it instead of the registers" '[[ "$OUT" == *"Save a close-out now:"*"$L"*"agent-log.sh append"* && "$OUT" != *DECISIONS.md* && "$OUT" != *TASKS.md* ]]'
OUT=$(autopilot)
check "the close-out names it instead of the registers" '[[ "$OUT" == *"$L"*"3. Write one close-out summary"* && "$OUT" != *DECISIONS.md* && "$OUT" != *TASKS.md* ]]'
notokens

# --- 4. on-session-start and the launcher: open items ------------------------------------
item 2 open; item 3 in-work; item 4 waiting-legal; item 4.1 waiting-x; item 5 deferred; item 6 done; item 7 dropped
OUT=$(start)
check "items by state, with the path" '[[ "$OUT" == *"$L"*"2 open, 1 in-work, 2 waiting, 1 deferred"* && "$OUT" != *"open task(s)"* ]]'
OUT=$(launch)
check "the launcher says the same" '[[ "$OUT" == *"$L"*"2 open, 1 in-work, 2 waiting, 1 deferred"*reached-the-end && "$OUT" != *"open task(s)"* ]]'
unreadable() {
  check "session start: $1 says unreadable, no number" 'OUT=$(start); [[ "$OUT" == *"$L"*unreadable* && "$OUT" != *" open,"* && "$OUT" != *"open task(s)"* ]]'
  check "launcher: $1 says unreadable, no number" 'OUT=$(launch); [[ "$OUT" == *"$L"*unreadable*reached-the-end && "$OUT" != *" open,"* && "$OUT" != *"open task(s)"* ]]'
}
echo '{"id":"8","state":' > "$L/8.json"; unreadable "a cut-off item"; rm "${L:?}/8.json"
i=0; while [ "$i" -lt 2000 ]; do i=$((i + 1)); printf '{"id":"%s","kind":"task","title":"t","state":"open","owner":"","detail":"","choices":[],"suggestion":"","answer":null,"earlier_answers":[],"links":[],"tags":[],"repos":[],"log":[]}\n' "$i" > "$L/$i.json"; done; rm "${L:?}/4.1.json"
# On a loaded machine the time bound may win: no number then, never a wrong one.
WRONG=0
for i in 1 2 3; do OUT=$(counts); case "$OUT" in "2000 0 0 0") break ;; "") ;; *) WRONG=1 ;; esac; done
check "2000 items: never a wrong number" '[ "$WRONG" -eq 0 ]'
check "2000 items: counted ($OUT)" '[ "$OUT" = "2000 0 0 0" ]'
reset; ledger; rm "${P:?}/.agent/DECISIONS.md" "${P:?}/.agent/LESSONS.md"
check "a project without .agent registers is oriented too" '[[ "$(start)" == *"1 open"* ]]'
item 1 done; check "nothing open" '[[ "$(start)" == *"$L"*"no open items"* ]]'
reset; ledger
fake slow 'print("5 0 0 0", flush=True); time.sleep(30)'; export MEGAVIBE_HOME="$T/slow"
S0=$SECONDS; OUT=$(counts); S1=$((SECONDS - S0))
check "a count that hangs is cut off ($S1 s), with no number" '[ -z "$OUT" ] && [ "$S1" -ge 4 ] && [ "$S1" -lt 20 ]'
unreadable "a count that hangs"
fake odd 'print("5 0 0")'; export MEGAVIBE_HOME="$T/odd"; unreadable "an odd answer"
export MEGAVIBE_HOME="$MV"

# python3 as a wrapper whose child keeps the output open: the limit holds, and nothing is left running.
mkdir -p "$T/wrap" "$T/after"
printf '#!/bin/bash\nsleep 40 & echo $! > "%s/child"\nwait\n' "$T" > "$T/wrap/python3"
printf '#!/bin/bash\nsleep 40 & echo $! > "%s/child"\nexec "%s" "$@"\n' "$T" "$PY" > "$T/after/python3"; chmod +x "$T/wrap/python3" "$T/after/python3"
gone() { local n=0; while kill -0 "$(cat "$T/child")" 2>/dev/null; do n=$((n + 1)); [ "$n" -lt 20 ] || return 1; sleep 0.1; done; }
S0=$SECONDS; OUT=$(PATH="$T/wrap:$PATH" found); S1=$((SECONDS - S0))
check "a python3 whose child hangs is cut off ($S1 s) with its child" '[ -z "$OUT" ] && [ "$S1" -lt 15 ] && gone'
S0=$SECONDS; OUT=$(PATH="$T/after:$PATH" found); S1=$((SECONDS - S0))
check "a child left behind does not delay the answer ($S1 s), and is ended" '[ "$OUT" = "$L" ] && [ "$S1" -lt 15 ] && gone'
# A hook that is ended meanwhile leaves no python3 behind without a limit.
printf '#!/bin/bash\necho $$ > "%s/child"\nexec sleep 40\n' "$T" > "$T/wrap/python3"
for sig in TERM KILL; do
  : > "$T/child"
  (cd "$P" && PATH="$T/wrap:$PATH" exec perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c '. "$1"; ledger_find; :' x "$HOOKS/ledger-path.sh") 2>/dev/null &
  HOOK_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ ! -s "$T/child" ] || break; sleep 0.1; done
  kill -"$sig" -"$HOOK_PID" 2>/dev/null; wait "$HOOK_PID" 2>/dev/null; sleep 3
  check "a hook ended by $sig leaves no python3 running" '[ -s "$T/child" ] && gone'
done
OUT=$( (cd "$P" && . "$HOOKS/ledger-path.sh" && ledger_find && mk "$P" && ledger_counts) 2>/dev/null); COUNTED=$(counts)
check "counts belong to the ledger that was found" '[ -n "$OUT" ] && [ "$OUT" != "0 0 0 0" ] && [ "$COUNTED" = "0 0 0 0" ]'
mv "$P/ledger" "$T/nearer-ledger"
check "the launcher keeps a LEDGER_DIR and LEDGER_UNCHECKED of the user" '[[ "$(LEDGER_DIR=mine- LEDGER_UNCHECKED=too- launch)" == *mine-too-reached-the-end ]]'

# A candidate the tool cannot judge: no claim that all is done.
echo '| 3 | c | done |' > "$P/.agent/TASKS.md"
mkdir -p "$T/nopy"; for c in grep perl; do ln -s "$(command -v "$c")" "$T/nopy/$c"; done
OUT=$(PATH="$T/nopy" launch)
check "launcher without python3: no claim that all tasks are complete" '[[ "$OUT" == *"could not be checked"*reached-the-end && "$OUT" != *"All tasks complete"* ]]'
rm -r "${L:?}"; check "launcher without a candidate: all complete, as before" '[[ "$(launch)" == *"All tasks complete. Ready for a new task."* ]]'

# --- 5. Freshness of the working context, readiness, compaction texts ----------------------
reset; wc_write 600; ledger
PRE=$(precompact); MSG=$(oncompact)
check "older items keep the working context fresh" '[[ "$PRE" == *"working context fresh."* && "$MSG" == *optional* ]]'
check "the preservation text names it" '[[ "$PRE" == *".agent/TASKS.md; "*"$L"* ]]'
check "the post-compact message and orientation name it, not OPEN.md" '[[ "$MSG" == *"$L"* && "$(orient)" == *"$L"*"megavibe ledger list"* && "$(orient)" != *OPEN.md* ]]'
echo x > "$L/OPEN.md"; echo '{"level":"area"}' > "$L/ledger.json"
check "OPEN.md and ledger.json do not make it stale" '[[ "$(precompact)" == *"working context fresh."* && "$(ready)" == *"fresh; /rehydrate optional"* ]]'
item 2 open 30
check "a newer item makes it stale (pre)" '[[ "$(precompact)" == *"working context stale."* ]]'
check "a newer item makes it stale (post)" '[[ "$(oncompact)" == *"Run /rehydrate"* ]]'
mv "$L/2.json" "$T/two.json"; ln -s "$T/two.json" "$L/2.json"
check "so does a symlinked item with a newer target" '[[ "$(precompact)" == *"working context stale."* && "$(ready)" == *"1 register(s) newer"* ]]'
check "a newer item makes it stale (readiness)" '[[ "$(ready)" == *"0 event(s), 1 register(s) newer"* ]]'
check "MEGAVIBE_LEDGER=0: still fresh" '[[ "$(MEGAVIBE_LEDGER=0 precompact)" == *"working context fresh."* && "$(MEGAVIBE_LEDGER=0 ready)" == *"fresh; /rehydrate optional"* ]]'
printf 'short\n' > "$P/.agent/FULL_CONTEXT.md"
check "with an empty log the recording steps name it" '[[ "$(oncompact)" == *"2. "*"$L"* ]]'

reset; ledger; rm "${P:?}/.agent/DECISIONS.md" "${P:?}/.agent/TASKS.md"
OUT=$(ready); RC=$?
check "readiness: a ledger stands in for missing registers" '[ "$RC" -eq 0 ] && [[ "$OUT" == *": READY"*"$L"* ]]'
echo "DECISION: x" > "$P/.agent/events/20260101T000009Z-x-000001.md"
for r in absent present; do
  OUT=$(ready); check "readiness, registers $r: the findings name the ledger only" '[[ "$OUT" == *"NOT READY"*"ledger: reconcile marked"*"ledger: reconcile item"* && "$OUT" != *DECISIONS.md* && "$OUT" != *TASKS.md* ]]'
  echo x | tee "$P/.agent/DECISIONS.md" > "$P/.agent/TASKS.md"
done
echo '{"id":' > "$L/9.json"
OUT=$(ready); check "readiness: an unreadable item is a finding" '[[ "$OUT" == *"NOT READY"*"ledger: its items are unreadable"* ]]'
rm "${L:?}/9.json"; mkdir -p "$T/two  spaces"; cp -R "$L" "$T/two  spaces/ledger"
OUT=$(MEGAVIBE_LEDGER="$T/two  spaces/ledger" ready); check "readiness: a path with two spaces survives" '[[ "$OUT" == *"ledger: $T/two  spaces/ledger"* ]]'
OUT=$(cd "$T" && /bin/bash "$HOOKS/compact-readiness.sh" --project "$P" --session "$SID" 2>&1)
check "readiness --project looks from that project" '[[ "$OUT" == *"$L"* ]]'
OUT=$(cd "$HOME" && /bin/bash "$HOOKS/compact-readiness.sh" --project=area/proj --session "$SID" 2>&1)
check "readiness --project=RELATIVE too" '[[ "$OUT" == *"$L"* ]]'
D="$HOME/decoy"; mkdir -p "$D/dir/proj" "$D/actual/sub" "$D/actual/proj/.agent/events" "$D/actual/proj/.agent/LOGS"; mk "$D/dir"; ln -s "$D/actual/sub" "$D/dir/link"
OUT=$(/bin/bash "$HOOKS/compact-readiness.sh" --project "$D/dir/link/../proj" --session "$SID" 2>&1)
check "readiness --project through a link and ..: no other folder's ledger" '[[ "$OUT" == *"NOT READY"*"DECISIONS.md is missing"* && "$OUT" != *ledger* ]]'
check "readiness writes nothing" '[ -z "$(ls -A "$P/.agent/LOGS")" ]'

check "no hook ended in its error trap" '! grep "failed at line" "$MV/hook-errors.log" 2>/dev/null'
echo "ledger-hooks tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
