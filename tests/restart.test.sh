#!/bin/bash
# Offline restart handover, hook and launcher regressions. Never talks to real tmux.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/megavibe-restart.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude"
mkdir -p "$T/bin" "$MEGAVIBE_HOME/scripts" "$CLAUDE_CONFIG_DIR/sessions" "$T/project/.agent/LOGS"
export PATH="$T/bin:$PATH" FIXTURE="$T"
# The owner PID is simulated; never consult a host process that reused 100.
kill() { if [ "${1:-}" = -0 ] && [ "${2:-}" = 100 ]; then [ "${OWNER_ALIVE:-0}" = 1 ]; else builtin kill "$@"; fi; }
export -f kill
cp "$REPO/scripts/restart.sh" "$MEGAVIBE_HOME/scripts/"
cat > "$T/bin/ps" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$FIXTURE/ps-calls"
case "$*" in
  '-o lstart= -p '*) echo 'Wed Nov 25 10:00:00 2026' ;;
  '-axo pid=,ppid=,lstart=,command='|'-axo pid=,ppid=,lstart=,comm=') echo scan >> "$FIXTURE/scans"; cat "$FIXTURE/processes" ;;
  '-o comm= -p '*) if [ "$4" = "${FIXTURE_CLAUDE_PID:-100}" ]; then echo "${FIXTURE_COMM:-/opt/bin/claude}"; elif [ "${FIXTURE_HOOK_COMM:-}" = __fail__ ]; then exit 1; else echo "${FIXTURE_HOOK_COMM:-bash}"; fi ;;
  '-o args= -p '*) if [ "$4" = "${FIXTURE_CLAUDE_PID:-100}" ] || [ -n "${FIXTURE_HOOK_ARGS:-}" ]; then if [ "$4" = "${FIXTURE_CLAUDE_PID:-100}" ]; then echo "${FIXTURE_ARGS:-claude}"; else echo "$FIXTURE_HOOK_ARGS"; fi; else echo bash; fi ;;
  '-o ppid= -p '*)
    if [ "$4" = "${FIXTURE_CLAUDE_PID:-100}" ]; then echo "$MEGAVIBE_RESTART_WRAPPER_PID"; else echo "${FIXTURE_CLAUDE_PID:-100}"; fi ;;
  *) exit 1 ;;
esac
STUB
cat > "$T/bin/tmux" <<'STUB'
#!/bin/bash
case "$1" in
  list-panes) printf '300\tbuild:%%3\n' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/bin/"*
cd "$T/project"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
export MEGAVIBE_RESTART_WRAPPER_PID=$$ MEGAVIBE_RESTART_OWNER=fixture-owner
helper() {
  if [ "$1" = request ] && [ -n "${2:-}" ]; then
    jq -nc --arg s "$2" '{sessionId:$s}' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
  fi
  if [ "$1" = complete ]; then
    bash "$REPO/scripts/restart.sh" "$@" "$(jq -r .generation "$MEGAVIBE_RESTART_MARKER")" || return
    # Model the matching replacement for these handover-content tests. The
    # lifecycle suite separately exercises replace and its ownership checks.
    export MEGAVIBE_RESTART_PICKUP="$(jq -r .generation "$MEGAVIBE_RESTART_MARKER")"
    jq '.replacementPid = "100"' "$MEGAVIBE_RESTART_MARKER" > "$T/record"
    mv "$T/record" "$MEGAVIBE_RESTART_MARKER"
  else
    bash "$REPO/scripts/restart.sh" "$@"
  fi
}
hook() { printf '%s' "$1" | bash "$REPO/template/.claude/hooks/on-session-start.sh"; }
export MEGAVIBE_RESTART_MARKER="$MEGAVIBE_HOME/.restart-session.100"
cat > "$T/processes" <<'DATA'
100 10 Wed Nov 25 10:00:00 2026 claude
200 100 Wed Nov 25 10:01:00 2026 test-server --host 127.0.0.1
300 100 Wed Nov 25 10:02:00 2026 long-build
400 100 Wed Nov 25 10:03:00 2026 monitor-output
500 1 Wed Nov 25 09:00:00 2026 unrelated
DATA
helper request alpha 100 >/dev/null
cat > "$T/processes" <<'DATA'
100 10 Wed Nov 25 10:00:00 2026 claude
200 100 Wed Nov 25 10:01:00 2026 test-server --host 127.0.0.1
300 1 Wed Nov 25 10:02:00 2026 long-build
400 1 Wed Nov 25 10:03:00 2026 monitor-output
500 1 Wed Nov 25 09:00:00 2026 unrelated
DATA
printf '[{"id":"bg1","command":"test-build","started":123,"path":"/example/build.output"}]' > .agent/LOGS/.restart-tasks.alpha.json
out=$(helper capture alpha 100)
f=.agent/sessions/alpha/restart-handover.txt
check 'request captures tasks and arms only own marker' '[ "$(jq -r .sessionId "$MEGAVIBE_RESTART_MARKER")" = alpha ] && [ ! -e "$MEGAVIBE_HOME/.restart-session" ] && grep -q "bg1" "$f" && grep -q "start: 123; output: /example/build.output" "$f"'
check 'survival is explicitly unverified' 'grep -q "expected to end with the session" "$f" && grep -q "may survive (not verified)" "$f" && ! grep -q ": survives session" "$f" && ! grep -q unrelated "$f"'
echo 'Purpose: scheduled prompt checks the build every hour; re-arm if still needed.' >> "$f"
helper capture alpha 100
check 'recapture keeps authored notes' 'grep -q Purpose: "$f"'
helper complete alpha 100 || true
out=$(hook '{"source":"resume","session_id":"alpha"}')
check 'resume reminder works in otherwise empty project' 'printf "%s" "$out" | jq -e ".hookSpecificOutput.additionalContext | contains(\"Before the restart you had these running\") and contains(\"say which you dropped\") and contains(\"scheduled prompt\")" >/dev/null'
check 'shown once and original file retained' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = shown ] && [ -f "$f" ] && [ -z "$(hook '\''{"source":"resume","session_id":"alpha"}'\'')" ]'
check 'other conversation has no reminder' '[ -z "$(hook '\''{"source":"resume","session_id":"beta"}'\'')" ]'
check 'compact does not consume a handover' '[ -z "$(hook '\''{"source":"compact","session_id":"alpha"}'\'')" ]'
helper request alpha 100 >/dev/null
check 'next restart archives shown generation and carries model notes' '[ ! -e .agent/sessions/alpha/restart-handover.shown ] && ls .agent/sessions/alpha/restart-handover.*.txt >/dev/null && grep -q "Purpose:" "$f"'
helper capture alpha 100
helper complete alpha 100 || true
printf 'project knowledge\n%.0s' 1 2 3 4 5 6 > .agent/DECISIONS.md
out=$(hook '{"source":"startup","session_id":"alpha"}')
: > .agent/DECISIONS.md
check 'startup emits one reminder even with project knowledge' 'printf "%s" "$out" | jq -se "length == 1 and (.[0].hookSpecificOutput.additionalContext | contains(\"Before the restart\"))" >/dev/null'
check 'traversal id rejected' '! helper request ../bad 100 >/dev/null 2>&1 || [ ! -e .agent/bad ]'
helper request reuse 100 >/dev/null
helper capture reuse 100
# Same pid, different start time must not be inherited.
sed 's/400 1 Wed Nov 25 10:03:00/400 1 Wed Nov 25 11:03:00/' "$T/processes" > "$T/new"
mv "$T/new" "$T/processes"
helper request reuse 100 >/dev/null
check 'reused pid is not attributed' '! grep -q "PID 400" .agent/sessions/reuse/restart-handover.txt'
# Missing identity must never arm a fallback restart.
rm -f "$MEGAVIBE_RESTART_MARKER"
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
rc=0; out=$(helper request 2>&1) || rc=$?
check 'unknown id skips without marker or continue fallback' '[ "$rc" != 0 ] && [[ "$out" == *"skipped: session id unavailable"* ]] && [ ! -e "$MEGAVIBE_RESTART_MARKER" ]'
# Use the real watch hook with harmless inputs and disk checking disabled.
export MEGAVIBE_BG_WATCH=0 MEGAVIBE_DISK_WATCH=0
helper request registry 100 >/dev/null
printf '{"hook_event_name":"Stop","session_id":"registry","background_tasks":[{"id":"monitor1","status":"running","command":"watch-output","startTime":44,"outputFile":"/example/watch.output"},{"id":"done1","status":"completed","command":"finished"}]}' | bash "$REPO/template/.claude/hooks/watch-background.sh"
helper capture registry 100
check 'registry captures task metadata without commands, excludes completed tasks' 'grep -q monitor1 .agent/sessions/registry/restart-handover.txt && ! grep -q finished .agent/sessions/registry/restart-handover.txt && grep -q "start: 44" .agent/sessions/registry/restart-handover.txt'
cp .agent/LOGS/.restart-tasks.registry.json "$T/registry-before"
printf '{"hook_event_name":"Stop","session_id":"registry","transcript_path":"/example/registry/subagents/agent-worker.jsonl","background_tasks":[]}' | bash "$REPO/template/.claude/hooks/watch-background.sh"
check 'subagent Stop cannot erase parent registry snapshot' 'cmp -s "$T/registry-before" .agent/LOGS/.restart-tasks.registry.json'
# SessionEnd captures on an armed restart, while ordinary exits stay inert.
rm -f "$MEGAVIBE_RESTART_MARKER"
printf '{"session_id":"ordinary"}' | bash "$REPO/template/.claude/hooks/on-session-end.sh"
check 'ordinary SessionEnd creates no handover' '[ ! -e .agent/sessions/ordinary/restart-handover.txt ]'
helper request ending 100 >/dev/null
printf '{"session_id":"ending"}' | bash "$REPO/template/.claude/hooks/on-session-end.sh"
check 'armed SessionEnd preserves full id and creates handover before cleanup' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ] && [ -f .agent/sessions/ending/restart-handover.txt ]'
rm -f "$MEGAVIBE_RESTART_MARKER"
: > "$MEGAVIBE_HOME/.restart-session"
printf '{"session_id":"legacy-ending"}' | bash "$REPO/template/.claude/hooks/on-session-end.sh"
check 'unrelated SessionEnd ignores shared legacy marker' '[ ! -e "$MEGAVIBE_RESTART_MARKER" ] && [ -f "$MEGAVIBE_HOME/.restart-session" ] && [ ! -e .agent/sessions/legacy-ending/restart-handover.txt ]'
helper request before-clear 100 >/dev/null
printf '{"sessionId":"after-clear"}' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
printf '{"session_id":"after-clear"}' | bash "$REPO/template/.claude/hooks/on-session-end.sh"
check 'changed conversation at exit cancels the old request' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = cancelled ] && [ -z "$(helper show before-clear || true)" ] && grep -q not-restarted .agent/sessions/before-clear/restart-handover.status'
# Preview uses this session's evidence before a restart is armed.
export MEGAVIBE_BG_WATCH=1
rm -f "$MEGAVIBE_RESTART_MARKER"
printf '{"hook_event_name":"Stop","session_id":"preview","background_tasks":[{"id":"finished","status":"completed"},{"id":"own-job","status":"running"}]}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"preview","tool_input":{"run_in_background":true,"command":"build-example"},"tool_response":{"backgroundTaskId":"new-job"}}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
printf '[{"id":"other-job"}]' > .agent/LOGS/.restart-tasks.other.json
out=$(helper tasks preview 2>/dev/null || true)
check 'preview lists current session tasks before arming' '[[ "$out" == *own-job* && "$out" == *new-job* && "$out" != *finished* && "$out" != *other-job* ]] && [ ! -e "$MEGAVIBE_RESTART_MARKER" ] && [ ! -d .agent/sessions/preview ]'
printf '{"sessionId":"preview"}' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
check 'preview defaults to the owning session' '[ "$(helper tasks)" = "$out" ]'
printf '{"hook_event_name":"Stop","session_id":"preview","background_tasks":[]}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
out=$(helper tasks preview 2>/dev/null || true)
check 'preview distinguishes observed empty registry from unavailable evidence' '[[ "$out" == *"No running tasks observed"* ]] && [[ "$(helper tasks missing 2>/dev/null)" == *"Registry unavailable"* ]]'
printf 'malformed\n' > .agent/LOGS/.restart-tasks.preview.json
printf '{"hook_event_name":"Stop","session_id":"preview","background_tasks":[{"id":"recovered-job","status":"running"}]}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
check 'fresh Stop repairs a malformed snapshot' '[[ "$(helper tasks preview)" == *recovered-job* ]]'
printf 'new\n' > "$MEGAVIBE_HOME/.update-applied"
nudge() { printf '%s' "$1" | MEGAVIBE_LAUNCH_VERSION=old bash "$REPO/template/.claude/hooks/nudge-restart.sh"; }
out=$(nudge '{"session_id":"preview","agent_id":"worker","background_tasks":[]}')
check 'subagent Stop leaves the restart offer to its parent' '[ -z "$out" ]'
printf '{"hook_event_name":"PostToolUse","session_id":"preview","tool_name":"Read","tool_input":{"file_path":"example"}}' |
  MEGAVIBE_LAUNCH_VERSION=old bash "$REPO/template/.claude/hooks/log-tool-event.sh" > "$T/mid-turn"
check 'mid-turn update leaves the restart offer to Stop' '! grep -q /megavibe-restart "$T/mid-turn" && [ ! -e .agent/sessions/preview/.update-nudge-seen ]'
out=$(nudge '{"session_id":"preview","background_tasks":[{"id":"live-job","status":"running"},{"id":"finished","status":"completed"}]}')
check 'live Stop reports its own running work and defers the offer' 'printf "%s" "$out" | jq -e '\''.systemMessage | startswith("Harness background tasks") and contains("live-job") and (contains("finished") or contains("/megavibe-restart") | not)'\'' >/dev/null'
out=$(nudge '{"session_id":"preview","background_tasks":[]}')
check 'idle Stop delivers the offer after listing the empty inventory, once' 'printf "%s" "$out" | jq -e '\''.systemMessage | index("No running tasks observed") < index("/megavibe-restart")'\'' >/dev/null && [ -z "$(nudge '\''{"session_id":"preview","background_tasks":[]}'\'')" ]'

jq -nc '{hook_event_name:"Stop",session_id:"large",background_tasks:[range(8000) | {id:("job-\(. )-" + ("x"*110)),status:"running",type:"shell"}]}' > "$T/large-stop"
MEGAVIBE_LAUNCH_VERSION=old bash "$REPO/template/.claude/hooks/nudge-restart.sh" < "$T/large-stop" > "$T/large-notice" 2> "$T/large-errors"
check 'large Stop notice is delivered, bounded and points to a full inventory' '[ ! -s "$T/large-errors" ] && jq -e '\''.systemMessage | length < 4000 and contains("8000") and contains(".agent/LOGS/")'\'' "$T/large-notice" >/dev/null'
check 'large Stop notice points to all 8000 task IDs' '[ -f .agent/LOGS/.restart-notice.large.txt ] && [ "$(wc -l < .agent/LOGS/.restart-notice.large.txt)" -eq 8000 ] && grep -q job-7999- .agent/LOGS/.restart-notice.large.txt'
now=$(date +%s)
jq -nc --argjson now "$now" '{id:("job-7999-" + ("x"*110)),kind:"bash",path:"",started:($now-700),nudged:0}' > .agent/LOGS/.bg-tasks.large.jsonl
bash "$REPO/template/.claude/hooks/watch-background.sh" < "$T/large-stop" > "$T/large-heartbeat"
check 'large watcher block stays bounded and retains the full inventory and due list' 'jq -e '\''.decision == "block" and (.reason | length < 4000 and contains("8000") and contains(".agent/LOGS/.background-reminder.large.txt"))'\'' "$T/large-heartbeat" >/dev/null && grep -q "Need a heartbeat (1)" .agent/LOGS/.background-reminder.large.txt && grep -q "bash task job-7999-" .agent/LOGS/.background-reminder.large.txt'

large_snapshot=.agent/LOGS/.restart-tasks.large.json
check 'watcher records the full large inventory' '[ "$(jq length "$large_snapshot")" = 8000 ]'
printf '{"hook_event_name":"Stop","session_id":"large","background_tasks":[{"id":"only-live","status":"running","type":"shell"}]}' |
  bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
check 'fresh small Stop replaces the large inventory' 'jq -e '\''map(.id) == ["only-live"]'\'' "$large_snapshot" >/dev/null'

now=$(date +%s)
jq -nc --argjson now "$now" '{id:"overdue",kind:"bash",path:"",started:($now-700),nudged:0}' > .agent/LOGS/.bg-tasks.heartbeat.jsonl
heartbeat_stop='{"hook_event_name":"Stop","session_id":"heartbeat","background_tasks":[{"id":"overdue","status":"running","type":"shell"},{"id":"other-live","status":"running","type":"shell"}]}'
watch_stop() { printf '%s' "$1" | bash "$REPO/template/.claude/hooks/watch-background.sh"; }
out=$(watch_stop "$heartbeat_stop")
check 'heartbeat block leads with all live tasks and identifies only the overdue task' 'printf "%s" "$out" | jq -e '\''.decision == "block" and (.reason | split("Need a heartbeat") | length == 2 and (.[0] | contains("overdue") and contains("other-live")) and (.[1] | contains("overdue") and (contains("other-live") | not)))'\'' >/dev/null'
check 'heartbeat block is suppressed inside a Stop cycle and after the nudge' '[ -z "$(watch_stop "$(jq -c '\''.stop_hook_active = true'\'' <<< "$heartbeat_stop")")" ] && [ -z "$(watch_stop "$heartbeat_stop")" ]'

mkdir "$T/no-jq"
for cmd in ps cat tr; do ln -s "$(command -v "$cmd")" "$T/no-jq/$cmd"; done
rc=0
out=$(PATH="$T/no-jq" /bin/bash "$REPO/scripts/restart.sh" tasks 2> "$T/no-jq-errors") || rc=$?
check 'default preview reports unknown with jq absent' '[ "$rc" = 0 ] && [[ "$out" == *"Registry unavailable"* || "$out" == *"Registry unreadable"* ]] && [ ! -s "$T/no-jq-errors" ]'
check 'explicit preview gives the same unknown result' '[ "$out" = "$(PATH="$T/no-jq" /bin/bash "$REPO/scripts/restart.sh" tasks preview)" ]'
check 'hooks are quiet without jq' '[ -z "$(PATH="$T/no-jq" /bin/bash "$REPO/template/.claude/hooks/nudge-restart.sh" <<< "{}" 2>&1)" ] && [ -z "$(PATH="$T/no-jq" /bin/bash "$REPO/template/.claude/hooks/watch-background.sh" <<< "{}" 2>&1)" ]'
# PostToolUse evidence supplies task id/start time even before the next Stop.
printf '{"sessionId":"posttool"}' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"posttool","tool_input":{"run_in_background":true,"command":"build-example"},"tool_response":{"backgroundTaskId":"job123"}}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
helper request posttool 100 >/dev/null
check 'PostToolUse saves safe metadata and start time' 'grep -q job123 .agent/sessions/posttool/restart-handover.txt && ! grep -q "start: unknown" .agent/sessions/posttool/restart-handover.txt'
printf '{"hook_event_name":"Stop","session_id":"posttool","background_tasks":[]}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
check 'empty live registry clears finished task evidence' '[ "$(jq length .agent/LOGS/.restart-tasks.posttool.json)" = 0 ]'
printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"posttool","tool_input":{"run_in_background":true,"command":"curl --token FAKE_POST"},"tool_response":{"backgroundTaskId":"new-job"}}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
helper capture posttool 100
check 'new task after empty Stop is captured without its command' 'grep -q new-job .agent/sessions/posttool/restart-handover.txt && ! grep -rq FAKE_POST .agent/LOGS/.restart-tasks.posttool.json .agent/sessions/posttool'
printf '%s' '[{"id":"old","command":"curl --token FAKE_OLD","environment":{"X":"FAKE_ENV"}}]' > .agent/LOGS/.restart-tasks.posttool.json
printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"posttool","tool_input":{"run_in_background":true,"command":"curl --token FAKE_NEW"},"tool_response":{"backgroundTaskId":"newer-job"}}' | bash "$REPO/template/.claude/hooks/watch-background.sh" >/dev/null
check 'PostToolUse sanitizes retained legacy registry entries too' '! grep -rq FAKE_ .agent/LOGS/.restart-tasks.posttool.json'
# Missing/incomplete observations must not turn into a claim of no running work.
helper request no-registry 100 >/dev/null
check 'missing registry explicitly reported' 'grep -q "Registry unavailable" .agent/sessions/no-registry/restart-handover.txt'
# Two sessions never consume each other's files.
helper request beta 100 >/dev/null
hook '{"source":"resume","session_id":"alpha"}' >/dev/null
check 'showing alpha leaves beta pending' '[ -f .agent/sessions/beta/restart-handover.txt ] && [ ! -e .agent/sessions/beta/restart-handover.shown ]'
# Startup without a handover produces no restart output.
: > .agent/DECISIONS.md; : > .agent/LESSONS.md
check 'ordinary startup stays silent in an empty project' '[ -z "$(hook '\''{"source":"startup","session_id":"ordinary"}'\'')" ]'
# Review regressions: credentials, stale generations, delivery budget and cost.
cat >> "$T/processes" <<'DATA'
600 100 Wed Nov 25 10:09:00 2026 curl --api-key FAKE_KEY --token=FAKE_TOKEN --secret FAKE_SECRET --password FAKE_PASSWORD -H 'Authorization: Bearer FAKE_BEARER' https://user:FAKE_URL@example.test
601 100 Wed Nov 25 10:10:00 2026 PRIVATE_ENV=FAKE_ENV command --auth FAKE_AUTH
DATA
printf '%s' '[{"id":"cred-task","command":"curl --token FAKE_REGISTRY", "environment":{"HOME":"FAKE_ENV"}, "description":"FAKE_DESCRIPTION"}]' > .agent/LOGS/.restart-tasks.credentials.json
helper request credentials 100 >/dev/null
check 'credentials absent at every restart persistence boundary' '! grep -rq "FAKE_" .agent/sessions/credentials'
check 'handover and snapshots are owner-only' '[ "$(stat -c %a .agent/sessions/credentials/restart-handover.txt 2>/dev/null || stat -f %Lp .agent/sessions/credentials/restart-handover.txt)" = 600 ] && [ "$(stat -c %a .agent/sessions/credentials/restart-processes.json 2>/dev/null || stat -f %Lp .agent/sessions/credentials/restart-processes.json)" = 600 ]'
helper request cancelled 100 >/dev/null
helper cancel cancelled 100 || true
check 'cancelled capture is retained but never reminded' '[ -f .agent/sessions/cancelled/restart-handover.txt ] && grep -q not-restarted .agent/sessions/cancelled/restart-handover.status && [ -z "$(helper show cancelled || true)" ]'
helper request pending 100 >/dev/null
check 'uncompleted request is not an active reminder' '[ -z "$(helper show pending || true)" ]'
helper request delayed 100 >/dev/null
echo 'Purpose: keep authored notes.' >> .agent/sessions/delayed/restart-handover.txt
printf '[{"id":"newly-started-task"}]' > .agent/LOGS/.restart-tasks.delayed.json
sed '/^200 /d' "$T/processes" > "$T/new"; mv "$T/new" "$T/processes"
helper capture delayed 100
check 'exit capture refreshes tasks and removes disappeared processes, preserves notes' 'grep -q newly-started-task .agent/sessions/delayed/restart-handover.txt && ! grep -q "PID 200" .agent/sessions/delayed/restart-handover.txt && grep -q "Purpose:" .agent/sessions/delayed/restart-handover.txt'
helper complete delayed 100 || true
python3 - <<'LARGE'
from pathlib import Path
p=Path('.agent/sessions/delayed/restart-handover.txt')
with p.open('a') as f: f.write('x'*12722)
LARGE
out=$(helper show delayed)
check 'large reminder is bounded, counted, points to full retained file and marked shown' 'printf "%s" "$out" | jq -e '\''.hookSpecificOutput.additionalContext | length < 2000 and contains("restart-handover.txt") and contains("observations") and contains("Read the full")'\'' >/dev/null && [ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = shown ]'
helper request delivery 100 >/dev/null
helper capture delivery 100
helper complete delivery 100 || true
python3 - "$REPO/scripts/restart.sh" <<'BROKEN'
import os, subprocess, sys
r, w = os.pipe()
os.close(r)
result = subprocess.run(["bash", sys.argv[1], "show", "delivery"], stdout=w, stderr=subprocess.PIPE)
assert result.returncode != 0
assert len(result.stderr.splitlines()) == 1
assert b'.agent/sessions/delivery/restart-handover.txt' in result.stderr
os.close(w)
BROKEN
check 'failed output does not consume reminder' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = restarted ]'
rm -f "$T/scans" "$T/ps-calls" "$MEGAVIBE_RESTART_MARKER"
printf '{"hook_event_name":"Stop","session_id":"never-restarted","stop_hook_active":true,"background_tasks":[]}' | MEGAVIBE_BG_WATCH=0 MEGAVIBE_DISK_WATCH=0 bash "$REPO/template/.claude/hooks/watch-background.sh"
check 'ordinary disabled Stop does not scan processes or persist restart processes' '[ ! -e "$T/ps-calls" ] && [ ! -d .agent/sessions/never-restarted ] && [ ! -e .agent/LOGS/.restart-tasks.never-restarted.json ]'
helper request safe-registry 100 >/dev/null
printf '%s' '{"hook_event_name":"Stop","session_id":"safe-registry","background_tasks":[{"id":"secret-job","status":"running","command":"curl --auth FAKE_WATCH","environment":{"X":"FAKE_ENV"},"description":"FAKE_DESCRIPTION"}]}' | MEGAVIBE_BG_WATCH=0 MEGAVIBE_DISK_WATCH=0 bash "$REPO/template/.claude/hooks/watch-background.sh"
check 'Stop registry drops commands descriptions and environment before persistence' '! grep -rq FAKE_ .agent/LOGS/.restart-tasks.safe-registry.json'
# The shipped restart function, with all external actions stubbed, tests the
# exact argv at re-exec rather than merely grepping its implementation.
sed -n '/^switch_compact() {/,/^}/p;/^restart_after_exit() {/,/^}/p' "$REPO/megavibe" > "$T/fn"
cat > "$MEGAVIBE_HOME/megavibe" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$FIXTURE/exec-args"
STUB
chmod +x "$MEGAVIBE_HOME/megavibe"
printf 'exit 0\n' > "$T/init"
launch_restart() {
  env BOLD= YELLOW= RESET= GREEN= NORMALIZE="$1" REPO_DIR= VERSION_FILE="$T/version" INIT_SCRIPT="$T/init" CLAUDE_PID=100 \
    bash -c 'export MEGAVIBE_RESTART_WRAPPER_PID=$$; source "$1";
      if [ "${ARM_RESTART:-0}" = 1 ]; then
        printf '\''{"sessionId":"alpha"}'\'' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
        bash "$MEGAVIBE_HOME/scripts/restart.sh" request alpha 100 >/dev/null
        bash "$MEGAVIBE_HOME/scripts/restart.sh" capture alpha 100
      fi
      do_update() { return 0; }; restore_launch_parent() { :; }; restart_after_exit' _ "$T/fn"
}
ARM_RESTART=1 launch_restart 0 >/dev/null
check 're-exec resumes exact marker id and keeps no-normalize' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --no-normalize --resume alpha)" ] && [ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = pending ]'
# A switch (/megavibe-restart --model/--effort): compact with the old model, then resume on the new one.
mkdir -p "$T/swbin" "$MEGAVIBE_HOME/sessions-state"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "$FIXTURE/claude-args"\nexit "${CLAUDE_STUB_RC:-0}"\n' > "$T/swbin/claude"; chmod +x "$T/swbin/claude"
switch_run() { rm -f "$MEGAVIBE_RESTART_MARKER" "$T/exec-args" "$T/claude-args"; PATH="$T/swbin:$PATH" ARM_RESTART=1 launch_restart 1 >"$T/switch-err" 2>&1 || true; }
printf '{"model":"claude-opus-5-5"}' > "$MEGAVIBE_HOME/sessions-state/alpha.json"
MEGAVIBE_SWITCH_MODEL=sonnet MEGAVIBE_SWITCH_EFFORT=medium switch_run
check 'switch: the marker carries the requested model and effort' '[ "$(jq -c .switch "$MEGAVIBE_RESTART_MARKER")" = "{\"model\":\"sonnet\",\"effort\":\"medium\"}" ]'
check 'switch: compacts headless with the model the conversation ran on' '[ "$(head -n 5 "$T/claude-args" 2>/dev/null | tr "\n" " ")" = "-p --resume alpha --model claude-opus-5-5 " ] && sed -n 6p "$T/claude-args" | grep -q "^/compact "'
check 'switch: resumes on the new model and effort and rehydrates' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --effort medium --model sonnet --resume alpha /rehydrate)" ]'
CLAUDE_STUB_RC=1 MEGAVIBE_SWITCH_MODEL=sonnet switch_run
check 'switch: a failed compaction switches without it and says so' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --model sonnet --resume alpha)" ] && grep -q "Compaction failed" "$T/switch-err"'
MEGAVIBE_SWITCH_EFFORT=high switch_run
check 'switch: effort alone resumes at that effort without compacting' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --effort high --resume alpha)" ] && [ ! -e "$T/claude-args" ]'
rm -f "$MEGAVIBE_HOME/sessions-state/alpha.json"
MEGAVIBE_SWITCH_MODEL=sonnet switch_run
check 'switch: an unknown old model switches without compacting' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --model sonnet --resume alpha)" ] && [ ! -e "$T/claude-args" ]'
printf '{"model":"sonnet"}' > "$MEGAVIBE_HOME/sessions-state/alpha.json"
MEGAVIBE_SWITCH_MODEL=sonnet switch_run
check 'switch: the same model needs no compaction' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --model sonnet --resume alpha)" ] && [ ! -e "$T/claude-args" ]'
switch_run
check 'no switch: the resume is unchanged and nothing is compacted' '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --resume alpha)" ] && [ ! -e "$T/claude-args" ] && [ "$(jq -r ".switch // \"none\"" "$MEGAVIBE_RESTART_MARKER")" = none ]'
rm -f "$MEGAVIBE_RESTART_MARKER" "$T/exec-args"
MEGAVIBE_SWITCH_MODEL='sonnet; rm -rf x' switch_run
check 'switch: a model that is not a model name is refused at request time' '[ ! -e "$T/exec-args" ] && grep -q "is not a model name" "$T/switch-err"'
rm -f "$MEGAVIBE_RESTART_MARKER" "$MEGAVIBE_HOME/sessions-state/alpha.json"

printf '{"sessionId":"owned"}' > "$CLAUDE_CONFIG_DIR/sessions/100.json"
: > "$MEGAVIBE_HOME/.restart-session"
rm -f "$MEGAVIBE_RESTART_MARKER" "$T/exec-args"
launch_restart 1 >/dev/null || true
check 'launcher ignores shared legacy marker even with registry id' '[ ! -e "$T/exec-args" ] && [ -f "$MEGAVIBE_HOME/.restart-session" ]'
rm "$CLAUDE_CONFIG_DIR/sessions/100.json"
: > "$MEGAVIBE_RESTART_MARKER"
rc=0; out=$(launch_restart 1 2>&1) || rc=$?
check 'launcher unknown-id skips instead of continuing' '[ "$rc" != 0 ] && [ ! -e "$T/exec-args" ] && [[ "$out" == *"skipped: session id unavailable"* ]]'
# Exercise both actual launcher branches, with only their outside services
# stubbed. This catches a resume branch accidentally bypassing restart handling.
sed -n '/^if $IS_RESUME; then/,/^# ─── Fresh start:/p' "$REPO/megavibe" > "$T/resume-branch"
sed -n '/^# Launch claude (foreground via wait/,$p' "$REPO/megavibe" > "$T/fresh-branch"
cat > "$T/branch-runner" <<'STUB'
set -euo pipefail
source "$FIXTURE/fn"
export MEGAVIBE_RESTART_WRAPPER_PID=$$
BOLD= YELLOW= RESET= GREEN= DIM= NORMALIZE=1 REPO_DIR= VERSION_FILE="$FIXTURE/version" INIT_SCRIPT="$FIXTURE/init"
IS_RESUME=true LOCK_DIR="$FIXTURE/no-lock" ROUTER_NOTE= STYLE_ARGS=() ROUTER_ARGS=()
do_update() { return 0; }
restore_launch_parent() { :; }
acquire_lock() { :; }
release_lock() { :; }
update_lock_pid() { :; }
record_launch() { echo recorded >> "$FIXTURE/recorded"; }
rc_name_prefix() { echo fixture; }
compute_router_args() { :; }
user_default_check() { :; }
compact_window_setup() { COMPACT_LINE=""; COMPACT_CARRY_ARGS=(); }
launch_claude() {
  bash -c 'echo "$PPID"' > "$FIXTURE/child-pid"
  read -r FIXTURE_CLAUDE_PID < "$FIXTURE/child-pid"
  export FIXTURE_CLAUDE_PID
  printf '{"sessionId":"exact-conversation"}' > "$CLAUDE_CONFIG_DIR/sessions/$FIXTURE_CLAUDE_PID.json"
  bash "$MEGAVIBE_HOME/scripts/restart.sh" request exact-conversation >/dev/null
  bash "$MEGAVIBE_HOME/scripts/restart.sh" capture exact-conversation
}
branch=$1; shift
source "$branch"
STUB
for branch in fresh resume; do
  rm -f "$T/exec-args" "$T/recorded"
  bash "$T/branch-runner" "$T/$branch-branch" --resume previous-conversation >/dev/null
  check "$branch launcher branch records and resumes exact conversation" '[ "$(cat "$T/exec-args")" = "$(printf "%s\n" --resume exact-conversation)" ] && [ "$(cat "$T/recorded")" = recorded ]'
done
check 'both installer paths ship restart helpers' 'grep -q '\''"$SCRIPT_DIR/scripts/restart.sh" "$SCRIPT_DIR/scripts/restart-all.sh"'\'' "$REPO/setup.sh" && grep -q '\''"$REPO_DIR/scripts/restart.sh" "$REPO_DIR/scripts/restart-all.sh"'\'' "$REPO/megavibe"'
check 'startup and resume use plain relative hook registrations' 'jq -e '\''[.hooks.SessionStart[] | .matcher as $m | .hooks[] | select(.command == ".claude/hooks/on-session-start.sh" or .command == ".claude/hooks/restart-pickup.sh") | [$m, .command]] | sort == [["resume", ".claude/hooks/restart-pickup.sh"], ["startup", ".claude/hooks/on-session-start.sh"]]'\'' "$REPO/template/.claude/settings.json" >/dev/null'
# Claude Code writes its registry entry after the SessionStart hooks and removes it
# before the SessionEnd hooks: capture and show must still find their own Claude.
export MEGAVIBE_RESTART_MARKER="$MEGAVIBE_HOME/.restart-session.noreg"
unset MEGAVIBE_RESTART_PICKUP FIXTURE_CLAUDE_PID
rm -rf .agent/sessions/noreg
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
helper capture noreg "" "" other >/dev/null || true
check 'capture without a registry entry confirms through the Claude executable' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
helper complete noreg 100 || true
out=$(hook '{"source":"resume","session_id":"noreg"}')
check 'pickup without a registry entry shows the handover' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = shown ] && printf "%s" "$out" | jq -e ".hookSpecificOutput.additionalContext" >/dev/null'
unset MEGAVIBE_RESTART_PICKUP
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
FIXTURE_COMM=/usr/bin/zsh FIXTURE_ARGS='/usr/bin/zsh -l' helper capture noreg "" "" other >/dev/null || true
check 'a non-Claude ancestor without a registry entry is no owner' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
FIXTURE_COMM=node FIXTURE_ARGS='node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js --resume x' helper capture noreg "" "" other >/dev/null || true
check 'an npm-installed Claude (node cli.js) is recognised' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
FIXTURE_COMM=node FIXTURE_ARGS='node app.js claude' helper capture noreg "" "" other >/dev/null || true
check 'node running another script is no Claude' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
FIXTURE_COMM=node FIXTURE_ARGS='node /usr/local/bin/claude --resume x' helper capture noreg "" "" other >/dev/null || true
check 'node running the claude launcher is recognised' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
# node with options and no script never loops (the hook would hang); a failed ps stops the walk; a native install
# running under its version's file name is recognised by its first argument
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
t0=$SECONDS; FIXTURE_HOOK_COMM=node FIXTURE_HOOK_ARGS='node --inspect' helper capture noreg "" "" other >/dev/null 2>&1 || true
check 'node with options and no script returns at once and is no owner' '[ $((SECONDS - t0)) -lt 5 ] && [ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
FIXTURE_HOOK_COMM=__fail__ helper capture noreg "" "" other >/dev/null 2>&1 || true
check 'an ancestor ps cannot read stops the walk (fails closed)' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
FIXTURE_COMM=2.1.337 FIXTURE_ARGS='/opt/claude/bin/claude --resume y' helper capture noreg "" "" other >/dev/null 2>&1 || true
check 'a native install named after its version is recognised by its launcher argument' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
# a native install under its version's name with a launcher path that contains a space, as the owner and as a nested
# child; node with an option that takes a value
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
FIXTURE_HOOK_COMM=2.1.337 FIXTURE_HOOK_ARGS='/opt/claude code/bin/claude --resume child' helper capture other-conversation "" "" other >/dev/null 2>&1 || true
check 'a nested native Claude with a spaced path never touches the parent request' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
FIXTURE_COMM=2.1.337 FIXTURE_ARGS='/opt/claude code/bin/claude --resume y' helper capture noreg "" "" other >/dev/null 2>&1 || true
check 'an owning native Claude with a spaced path is recognised' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
FIXTURE_COMM=node FIXTURE_ARGS='node --require ./preload.cjs /usr/local/bin/claude' helper capture noreg "" "" other >/dev/null 2>&1 || true
check 'node with an option that takes a value is recognised' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
for a in 'node /opt/npm global/bin/claude --resume x' 'node --max-old-space-size=4096 /opt/node modules/lib/node_modules/@anthropic-ai/claude-code/cli.js' '/opt/node dir/bin/node /usr/local/bin/claude'; do
  helper request noreg 100 >/dev/null
  rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
  FIXTURE_COMM=node FIXTURE_ARGS="$a" helper capture noreg "" "" other >/dev/null || true
  check "owning npm Claude recognised: $a" '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = confirmed ]'
done
# A nested Claude (or any node process) below the owner that cannot be identified stops the climb:
# its hook never reaches the parent's request, whether it would cancel or confirm it.
for sid in noreg other-conversation; do
  helper request noreg 100 >/dev/null
  rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
  FIXTURE_HOOK_COMM=node FIXTURE_ARGS='node --inspect /opt/my tool/server.js' helper capture "$sid" "" "" other >/dev/null 2>&1 || true
  check "unidentifiable node ancestor leaves the parent request alone ($sid)" '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
  FIXTURE_HOOK_COMM=/opt/bin/claude helper capture "$sid" "" "" other >/dev/null 2>&1 || true
  check "nested native Claude leaves the parent request alone ($sid)" '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = armed ]'
done
helper request noreg 100 >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/sessions/100.json"
helper capture noreg "" "" clear >/dev/null 2>&1 || true
check '/clear without a registry entry still cancels' '[ "$(jq -r .state "$MEGAVIBE_RESTART_MARKER")" = cancelled ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
bash "$REPO/tests/restart-lifecycle.test.sh"
