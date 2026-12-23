#!/bin/bash
# DO NOT use set -e — a hook must never fail the turn.
set -u

# Wall-time budget for the entire coverage pass, including jq and state reads.
# Test override: integer seconds, clamped to 0..10; invalid input uses 2.
BG_MATCH_DEADLINE_SECS=2
case "${MEGAVIBE_BG_MATCH_DEADLINE_SECS:-}" in
  [0-9]|[0-9][0-9]) BG_MATCH_DEADLINE_SECS=$((10#${MEGAVIBE_BG_MATCH_DEADLINE_SECS})) ;;
esac
[ "$BG_MATCH_DEADLINE_SECS" -le 10 ] || BG_MATCH_DEADLINE_SECS=10
# Zero deliberately skips matching (useful for deterministic timeout tests).

# Megavibe — a background task nobody is watching is a task that can crashloop
# forever.
#
# The harness notifies when a background task COMPLETES. A task that hangs, or
# restarts itself in a loop, never completes, so the notification never comes
# and silence looks exactly like progress. Sessions have waited an hour on
# that silence. The fix is a heartbeat: something that wakes the main thread
# on a clock, with fresh evidence, whether or not the task has finished.
#
# Two handlers, one script:
#   PostToolUse(Bash run_in_background | async Agent) — record when the task
#       started, and tell Claude to arm a Monitor heartbeat on its output
#       file now, with the exact loop to paste.
#   Stop — the harness hands every Stop hook `background_tasks`: the live
#       registry, each entry {id, type, status, description, command}. For
#       every RUNNING task older than CHECK_SECS with no other running task
#       whose command names it (that is what a heartbeat looks like from
#       here), block the stop once with "read the output now and judge". Once
#       per interval, all overdue tasks in one reason, and never when
#       stop_hook_active is set — that stop is the one this hook caused.
#       A Stop hook cannot wake Claude later; it can only refuse to let a
#       turn end on "waiting". The heartbeat is the mechanism, this is the
#       net under it.
#
# Measured payload shapes (2.1.27x), because the text Claude sees is composed
# by the harness and never reaches a hook:
#   Bash bg   tool_response = {backgroundTaskId, stdout:"", stderr:"", ...}
#             — no path. The output file exists at launch under
#             <tmp>/claude-<uid>/<cwd slug>/<launch id>/tasks/<id>.output.
#   Agent     tool_response = {isAsync:true, status:"async_launched",
#             agentId, outputFile, ...}; a synchronous run has no agentId.
#   Monitor   registry entry type "shell", command = the loop.
#   Stop      background_tasks = [{id, type: "shell"|"subagent", status,
#             description, command}], only tasks still known to the harness.
#
# State: .agent/LOGS/.bg-tasks.${SID}.jsonl — {id, path, kind, started,
# nudged} per task, appended at start, rewritten at Stop to the registry's
# live set. The registry says what is alive; this file only remembers when
# each task began and when it was last nudged. Per session, so two sessions
# in one checkout never nudge each other. PostToolUse only appends and Stop
# never overlaps a tool call, so no lock is needed.
#
# Env: MEGAVIBE_BG_CHECK_SECS sets the interval, clamped to 60..600 — a
# task may go at most that long unchecked, and the heartbeat Claude is told
# to arm beats 60 s under it so a heartbeating task is never also nudged.
# MEGAVIBE_BG_WATCH=0 switches the hook off.
#
# Triggered by: PostToolUse (Bash|Agent), Stop. Exit 0 always.

[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0
BG_OFF=0; [ "${MEGAVIBE_BG_WATCH:-1}" = "0" ] && BG_OFF=1   # opts out of the background-task checks only; the scratch check at Stop follows MEGAVIBE_DISK_WATCH

INPUT=$(cat 2>/dev/null || echo "")
[ -n "$INPUT" ] || exit 0

{
  IFS= read -r -d "" EVENT
  IFS= read -r -d "" TOOL
  IFS= read -r -d "" SID
  IFS= read -r -d "" STOP_ACTIVE
  IFS= read -r -d "" AGENT_CONTEXT
  IFS= read -r -d "" VALID_INVENTORY
} < <(printf '%s' "$INPUT" | jq -sj '
  # Exactly one object: a stream must never mix inventories from two sessions.
  select(length == 1) | .[0] | objects |
  select(.hook_event_name == "Stop" or .hook_event_name == "PostToolUse") |
  [ .hook_event_name, (.tool_name | if . == "Bash" or . == "Agent" then . else "" end), (.session_id | strings | select(test("\\A[A-Za-z0-9-]{1,64}\\z"))) // "",
    (.stop_hook_active == true | tostring),
    ((.agent_id // "") != "" or ((.transcript_path // "") | contains("/subagents/agent-")) | tostring),
    (.background_tasks | type == "array" and all(.[];
      type == "object" and (.id | type == "string" and length > 0) and
      (.status | type == "string" and length > 0)) | tostring)
  ] | map(. + "\u0000") | join("")' 2>/dev/null) || true
EVENT="${EVENT:-}"; TOOL="${TOOL:-}"; STOP_ACTIVE="${STOP_ACTIVE:-false}"

[ -n "${SID:-}" ] || exit 0
mkdir -p ".agent/LOGS" 2>/dev/null || true
# Both Stop reminders read this invocation, never an old snapshot or a sibling.
# Only identifiers are persisted here; commands and descriptions stay out.
inventory() (
  [ "${VALID_INVENTORY:-false}" = true ] && [ "$AGENT_CONTEXT" = false ] || return 1
  local report=".agent/LOGS/.background-inventory.$SID.json" tmp rendered
  [ ! -L "$report" ] && { [ ! -e "$report" ] || [ -f "$report" ]; } || return 1
  tmp=$(mktemp "$report.tmp.XXXXXX" 2>/dev/null) || return 1
  trap 'rm -f "$tmp"' EXIT
  printf '%s' "$INPUT" | jq '
    [.background_tasks[] | select(.status == "running") |
      {id: (.id | gsub("[^A-Za-z0-9_-]"; "?"))}]
    ' > "$tmp" 2>/dev/null || return 1
  # Render our own observation before publishing; another Stop may replace it.
  rendered=$(jq -r --arg file "$report" '
    "Harness background tasks (\(length) running in this session; expected to end with it):",
    (.[:8][] | "- \(.id | .[:128])"),
    "Full inventory: \($file). Separately started tmux jobs may keep running; name those before restarting."
    ' "$tmp" 2>/dev/null) || return 1
  mv -f "$tmp" "$report" 2>/dev/null || return 1
  printf '%s\n' "$rendered"
)
if [ "${1:-}" = --inventory ]; then
  [ "$EVENT" = Stop ] || exit 0
  inventory || true
  exit 0
fi
# Inventory-only calls must not depend on heartbeat configuration.
CHECK_SECS="${MEGAVIBE_BG_CHECK_SECS:-300}"
case "$CHECK_SECS" in ''|*[!0-9]*) CHECK_SECS=300 ;; esac
[ "$CHECK_SECS" -ge 60 ] || CHECK_SECS=60
[ "$CHECK_SECS" -le 600 ] || CHECK_SECS=600
BEAT_SECS=$((CHECK_SECS - 60))
[ "$BEAT_SECS" -ge 30 ] || BEAT_SECS=30

STATE=".agent/LOGS/.bg-tasks.${SID}.jsonl"
# Retain only task identifiers, times and local output paths, never commands,
# descriptions or environment. Process observation happens only at capture.
RESTART_STATE=".agent/LOGS/.restart-tasks.$SID.json"
previous_tasks() {
  jq -ces 'select(length == 1) | .[0] | arrays | map(select(type == "object"))' "$RESTART_STATE" 2>/dev/null || echo '[]'
}
recorded_tasks() {
  jq -sc 'map(select(type == "object"))' "$STATE" 2>/dev/null || echo '[]'
}
RESTART_ACTIVE=0
# With no request this costs only shell tests: no extra JSON or process work.
if [ -n "${MEGAVIBE_RESTART_MARKER:-}" ] && [ -f "$MEGAVIBE_RESTART_MARKER" ] &&
   [ -f "${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/restart.sh" ]; then
  bash "${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/restart.sh" active "$SID" >/dev/null 2>&1 && RESTART_ACTIVE=1
fi
if [ "$RESTART_ACTIVE" = 1 ] && [ "$EVENT" = Stop ] &&
   [ "$AGENT_CONTEXT" = false ] && [ "${VALID_INVENTORY:-false}" = true ]; then
  (umask 077; printf '%s' "$INPUT" | jq --slurpfile old <(previous_tasks) --slurpfile times <(recorded_tasks) '
    (reduce ($old[0] + $times[0])[] as $r ({}; .[$r.id | tostring] = $r)) as $known |
    [.background_tasks[] | select(.status == "running") | . as $r |
     ($known[$r.id] // {}) + $r |
     {id: (.id | gsub("[^A-Za-z0-9_-]"; "?") | .[:128]),
      started: ((.started // .startTime) | if type == "number" then . else null end),
      path: ((.path // .outputFile // "") | if type == "string" and startswith("/") and
        (test("(?i)key|token|secret|password|auth|bearer|://|[[:cntrl:]]") | not) then .[:256] else "[omitted]" end)}]
    ' > "$RESTART_STATE.tmp.$$" 2>/dev/null && mv "$RESTART_STATE.tmp.$$" "$RESTART_STATE") 2>/dev/null
fi
NOW=$(date +%s 2>/dev/null | tr -cd '0-9'); NOW="${NOW:-0}"
[ "$NOW" -gt 0 ] || exit 0

task_file() {  # id -> the harness's output file for it, or ""
  local uid f
  uid=$(id -u 2>/dev/null || echo 0)
  local mv=""
  if command -v perl >/dev/null 2>&1; then   # root lookup, glob and file test on a moved volume: one 3 s deadline, local paths still searched on a timeout
    mv=$(perl -e 'alarm shift; exec @ARGV' 3 bash -c 'r=$("$1" root 2>/dev/null) || exit 0; for f in "$r"/*/*/tasks/"$2".output; do [ -e "$f" ] && { printf "%s" "$f"; exit 0; }; done' _ "$HOME/.megavibe/scripts/scratch-root.sh" "$1" 2>/dev/null) || mv=""
  fi
  [ -z "$mv" ] || { printf '%s' "$mv"; return 0; }
  for f in "${TMPDIR:-/tmp}"/claude-"$uid"/*/*/tasks/"$1".output \
           /private/tmp/claude-"$uid"/*/*/tasks/"$1".output \
           /tmp/claude-"$uid"/*/*/tasks/"$1".output; do
    [ -e "$f" ] && { printf '%s' "$f"; return 0; }
  done
  return 0
}

# ---------------------------------------------------------------- PostToolUse
if [ "$EVENT" = "PostToolUse" ]; then
  [ "$BG_OFF" = 1 ] && exit 0
  case "$TOOL" in
    Bash)
      BG=$(printf '%s' "$INPUT" | jq -r '.tool_input.run_in_background // false' 2>/dev/null || echo false)
      [ "$BG" = "true" ] || exit 0
      ID=$(printf '%s' "$INPUT" | jq -r '.tool_response.backgroundTaskId // ""' 2>/dev/null || echo "")
      [ -n "$ID" ] || ID=$(printf '%s' "$INPUT" | jq -r '.tool_response | tostring' 2>/dev/null \
                          | sed -n 's/.*background with ID: \([A-Za-z0-9_-]*\).*/\1/p' | head -1)
      [ -n "$ID" ] || exit 0
      OUT=$(task_file "$ID")
      KIND=bash
      CMDTXT=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
      DESC=$(printf '%s' "$INPUT" | jq -r '.tool_input.description // "background task"' 2>/dev/null | cut -c1-80)
      ;;
    Agent)
      ID=$(printf '%s' "$INPUT" | jq -r 'select(.tool_response | type == "object")
             | select(.tool_response.status == "async_launched" or .tool_response.isAsync == true)
             | .tool_response.agentId // ""' 2>/dev/null || echo "")
      [ -n "$ID" ] || exit 0
      OUT=$(printf '%s' "$INPUT" | jq -r '.tool_response.outputFile // ""' 2>/dev/null || echo "")
      [ -n "$OUT" ] && [ -e "$OUT" ] || OUT=$(task_file "$ID")
      KIND=agent
      DESC=$(printf '%s' "$INPUT" | jq -r '.tool_response.description // .tool_input.description // "subagent"' 2>/dev/null | cut -c1-80)
      ;;
    *) exit 0 ;;
  esac
  # The id is pasted into generated shell text below: accept only the harness's own id shape.
  case $ID in ''|*[!A-Za-z0-9_-]*) exit 0 ;; esac

  # A Codex job is recognised by the COMMAND WORD of a segment, never by text anywhere in the
  # line: a prompt, a search pattern or a flag value that mentions codex must not turn an ordinary
  # task into one, nor hide a real one. The line is tokenised quote-aware (python3 shlex, as in
  # block-dangerous-bash.sh) and split at && || ; | & ( ) (a subshell or { group is a segment of its own). `codex exec` (not --ephemeral, which writes
  # no rollout), codex-review.sh, second-opinion.sh. Only codex-review.sh --as-reviewer without
  # --strict / MEGAVIBE_CODEX_SCRATCH=0 runs in a codex-review-scratch.* dir, which narrows the
  # search. Without python3, or on a line shlex cannot parse, nothing is a Codex job (the ordinary
  # output-file heartbeat applies).
  CODEXJOB=0; CSCRATCH=0
  if [ "$KIND" = "bash" ] && [ -n "${CMDTXT:-}" ] && command -v python3 >/dev/null 2>&1; then
    _cx=$(MV_CMD="$CMDTXT" python3 -I -c '
import os, shlex
try:
    lx = shlex.shlex(os.environ["MV_CMD"], posix=False, punctuation_chars=";&|()")
    lx.whitespace_split = True
    toks = list(lx)
except ValueError:
    print("0 0"); raise SystemExit
segs, cur = [], []
for t in toks:
    if t and set(t) <= set(";&|()"):
        segs.append(cur); cur = []
    else:
        cur.append(t)
segs.append(cur)
job = scratch = 0
for w in segs:
    # posix=False keeps quotes on a quoted token, so a quoted "&&" or "--strict" is never an
    # operator or a flag; only the command word itself is unquoted for comparison
    i = 1 if w[:1] == ["{"] else 0
    while i < len(w) and "=" in w[i] and not w[i].startswith("-") and (w[i][0].isalpha() or w[i][0] == "_"):
        i += 1
    env = w[:i]
    if i < len(w) and os.path.basename(w[i].strip(chr(34) + chr(39))) in ("bash", "sh", "zsh", "command", "exec"):
        i += 1
    if i >= len(w):
        continue
    cmd, rest = os.path.basename(w[i].strip(chr(34) + chr(39))), w[i + 1:]
    if cmd == "codex" and rest[:1] == ["exec"] and "--ephemeral" not in rest:
        job = 1
    elif cmd == "codex-review.sh":
        job = 1
        if "--as-reviewer" in rest and "--strict" not in rest and "MEGAVIBE_CODEX_SCRATCH=0" not in env and os.environ.get("MEGAVIBE_CODEX_SCRATCH") != "0":
            scratch = 1
    elif cmd == "second-opinion.sh":
        job = 1
print(job, scratch)
' 2>/dev/null) || _cx="0 0"
    CODEXJOB=${_cx%% *}; CSCRATCH=${_cx##* }
    case $CODEXJOB$CSCRATCH in [01][01]) ;; *) CODEXJOB=0; CSCRATCH=0 ;; esac
  fi

  # A subagent's calls carry an agent_id or a subagent transcript path.
  # It has no Monitor tool and its cache
  # expires after 5 minutes, so it gets the 170 s wait-slice rule (the spinouts skill)
  # instead of a heartbeat, and its task is not recorded for the parent's Stop check.
  if [ "$AGENT_CONTEXT" = true ]; then
    MSG="Background $KIND task $ID started${OUT:+. Output: $OUT}. Do not arm a Monitor (a subagent may not have one, and a long wait spends its 5 minute cache) and do not wait longer than 170 s in one tool call (your prompt cache expires after 5 minutes). Wait in slices: one Bash call with timeout 200000 that loops until the job's rc file is non-empty or SECONDS passes 170, then prints the rc, the log's byte count and its tail. Judge the log against what the job is (a build or test run that has not grown for two slices is hung, a server idling is healthy, repeating lines are a crashloop) and act on it. If the job has no rc file (or is an agent), check the output file's size and tail instead of an rc. If you would wait more than about 35 minutes in total, report the command, its log path and its rc path to the parent and stop."
    [ "$CODEXJOB" = 1 ] && MSG="$MSG This is a Codex job: its log and rc file show start-up errors and the exit status, but its progress is in its rollout. In each slice also run ~/.megavibe/scripts/codex-progress.sh --path --since $((NOW - 120)) once to find the job's rollout (exit 3 lists several: pick yours), then ~/.megavibe/scripts/codex-progress.sh --file <rollout> --brief for idle seconds and its last message. Unchanged bytes are a reason to look, not proof of a hang."
    jq -nc --arg m "$MSG" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $m}}'
    exit 0
  fi

  jq -nc --arg id "$ID" --arg p "$OUT" --arg k "$KIND" --argjson t "$NOW" \
    '{id:$id, path:$p, kind:$k, started:$t, nudged:0}' >> "$STATE" 2>/dev/null || true

  # Keep new tasks visible even when the previous Stop registry was empty.
  if [ "$RESTART_ACTIVE" = 1 ]; then
  (umask 077; jq -n --slurpfile old <(previous_tasks) --arg id "$ID" --arg p "$OUT" --argjson t "$NOW" '
    def safe:
      {id: (.id | tostring | gsub("[^A-Za-z0-9_-]"; "?") | .[:128]),
       started: (.started | if type == "number" then . else null end),
       path: ((.path // "") | if type == "string" and startswith("/") and
         (test("(?i)key|token|secret|password|auth|bearer|://") | not) then .[:256] else "[omitted]" end)};
    ($old[0] | map(select(.id != $id) | safe)) + [({id:$id, started:$t, path:$p} | safe)]
    ' > "$RESTART_STATE.tmp.$$" 2>/dev/null && mv "$RESTART_STATE.tmp.$$" "$RESTART_STATE")
  fi

  # The loop is built by jq so the path is shell-quoted whatever it contains.
  # No path resolved → no loop: a loop on a placeholder reports 0 bytes
  # forever, which reads as a hang and gets a healthy task killed.
  if [ -n "$OUT" ] || [ "$CODEXJOB" = 1 ]; then
    if [ "$KIND" = "bash" ]; then
      LOOP=$(jq -nr --arg p "$OUT" --arg id "$ID" --argjson s "$BEAT_SECS" '
        "f=" + ($p|@sh) + "; last=0; while sleep " + ($s|tostring) + "; do s=$(wc -c <\"$f\" 2>/dev/null | tr -d \" \" || echo 0); printf '"'"'bg " + $id + ": %s bytes (+%s) | %s\\n'"'"' \"$s\" \"$((s-last))\" \"$(tail -c 200 \"$f\" 2>/dev/null | tr '"'"'\\n'"'"' '"'"' '"'"')\"; last=$s; done"')
      READ="Each beat is the byte delta and the tail. Judge it against what the task IS: a build or test run at +0 for two beats is hung; a server idling at +0 is healthy; a file that keeps growing with the same lines repeating is a crashloop. Read the output file before acting, then act — kill it, fix it, or say it is fine."
      # A Codex job's stdout is usually redirected, so its .output file stays empty and
      # `-o FILE` holds only the final message: the real progress log is the rollout
      # under ~/.codex/sessions. Watch that instead (codex-progress.sh --brief).
      if [ "$CODEXJOB" = 1 ]; then
        # No command parsing: the command text cannot tell which rollout is this job's
        # (a quoted prompt may contain "-C" or "git -C"). The loop looks for rollouts that
        # started shortly before this hook ran, pins one only when exactly one exists, and
        # says "ambiguous" otherwise; a review run is narrowed to the scratch-dir glob.
        CSEL=""
        [ "$CSCRATCH" = 1 ] && CSEL="--cwd '*/codex-review-scratch.*'"
        SINCE=$((NOW - 120))
        LOOP="P=~/.megavibe/scripts/codex-progress.sh; F=; last=0; while sleep $BEAT_SECS; do if [ -z \"\$F\" ]; then F=\$(\"\$P\" --path $CSEL --since $SINCE 2>&1) || { printf 'codex $ID: %s\\n' \"\$(printf %s \"\$F\" | head -c 300 | tr '\\n' ' ')\"; F=; continue; }; fi; b=\$(wc -c <\"\$F\" | tr -d ' '); printf 'codex $ID: +%s bytes | %s\\n' \"\$((b-last))\" \"\$(\"\$P\" --file \"\$F\" --brief | cut -c1-300)\"; last=\$b; done"
        READ="This is a Codex job: its Bash .output file is empty when stdout is redirected and -o FILE holds only the final message, so this heartbeat reads the job's rollout under ~/.codex/sessions through codex-progress.sh (the first beats may say 'no matching rollout yet'). It pins one rollout; if it says ambiguous (several Codex jobs started together), run ~/.megavibe/scripts/codex-progress.sh --path $CSEL --since $SINCE yourself, pick the job's file, and re-arm with --file. +0 bytes is a reason to look, not proof of a hang: Codex can reason for minutes without writing an event. Read the idle seconds and the last message, check the process is alive (ps), and keep the job unless it is idle past about 10 minutes or its process is gone. The job's own log and rc file still carry start-up errors and the exit status."
      fi
    else
      LOOP=$(jq -nr --arg p "$OUT" --arg id "$ID" --argjson s "$BEAT_SECS" '
        "f=" + ($p|@sh) + "; last=0; while sleep " + ($s|tostring) + "; do n=$(wc -l <\"$f\" 2>/dev/null | tr -d \" \" || echo 0); t=$(tail -1 \"$f\" 2>/dev/null | jq -r '"'"'[.message.content[]? | select(.type==\"tool_use\") | .name] | join(\",\")'"'"' 2>/dev/null); printf '"'"'agent " + $id + ": %s entries (+%s) | last tools: %s\\n'"'"' \"$n\" \"$((n-last))\" \"${t:-none}\"; last=$n; done"')
      READ="Each beat is the transcript's entry delta and the last tools it called. +0 entries for two beats is a stall; the same tool names for many beats is a loop — SendMessage the agent or TaskStop it. Never Read that .output file whole: it is the subagent's full JSONL transcript."
    fi
    ARM="Arm a heartbeat NOW with the Monitor tool (if Monitor is not in your tool set, ToolSearch \"select:Monitor\" first). description: \"heartbeat $ID\"; timeout_ms: the task's budget, at most 3600000; command:
$LOOP
$READ When the task's completion notification arrives, TaskStop the heartbeat. If Monitor is unavailable, run the same loop with a fixed beat count through Bash run_in_background instead — its completion is then the wake-up."
  else
    ARM="Arm a heartbeat NOW with the Monitor tool on the output file named in the tool result: every ${BEAT_SECS}s print its byte count, the delta since the last beat, and its tail. Judge each beat against what the task is (a build at +0 is hung, an idle server at +0 is fine, repeating lines are a crashloop), read the file before acting, and TaskStop the heartbeat when the completion notification arrives."
  fi
  MSG="Background $KIND task $ID started ($DESC)${OUT:+. Output: $OUT}. Do NOT end your turn waiting for it: a task that hangs or crashloops never sends a completion notification, and silence looks like progress. $ARM"
  jq -nc --arg m "$MSG" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $m}}'
  exit 0
fi

# ----------------------------------------------------------------------- Stop
[ "$EVENT" = "Stop" ] || exit 0
# This stop was caused by a block from a Stop hook (ours or another). Never
# block again inside that cycle, or the turn can never end.
[ "$STOP_ACTIVE" = "true" ] && exit 0
# A named main session can carry agent_type. The agent ID and transcript
# identify agent context when the harness routes it through Stop.
[ "$AGENT_CONTEXT" = false ] || exit 0

# The session's own scratch over its budget (default 2 GB, MEGAVIBE_SCRATCH_BUDGET_GB; 0 off; opt out
# with MEGAVIBE_DISK_WATCH=0): refuse "done" once, the way an unwatched task does. The block repeats only
# when the scratch has grown another 256 MB since the last one, so a session that cleaned up, moved the
# large thing to a deliverable, or named it and its size in its report is not blocked again.
DW="${HOME:-}/.megavibe/scripts/disk-watch.sh"
SCR_REASON=""; SCR_NOTICE=""; SCR_KB=0; SCR_ST=""
# One block for everything this Stop has to say: the scratch reason and the background-task reason travel
# together, because the second Stop of a cycle (stop_hook_active) exits at once and would swallow whichever
# check came second. The scratch latch is recorded before the block is printed: if it cannot be written,
# a block would repeat on every Stop.
emit_stop() {  # extra reason text (may be empty); exits
  local r="$1" json
  if [ -n "$SCR_REASON" ]; then r="${SCR_REASON}${r:+

$r}"; fi
  [ -n "$r$SCR_NOTICE" ] || exit 0
  json=$(jq -nc --arg r "$r" --arg n "$SCR_NOTICE" '
    (if $r != "" then {decision: "block", reason: $r} else {} end)
    + (if $n != "" then {systemMessage: $n} else {} end)' 2>/dev/null) || json=""
  if [ -n "$json" ]; then
    if [ -n "$SCR_REASON" ] && [ -n "$SCR_ST" ] && ! printf '%s' "$SCR_KB" > "$SCR_ST" 2>/dev/null; then
      # latch not writable: drop the scratch part so it cannot repeat on every Stop, keep the rest
      r=${r#"$SCR_REASON"}; r=${r#$'\n\n'}; SCR_REASON=""
      if [ -n "$r$SCR_NOTICE" ]; then
        json=$(jq -nc --arg r "$r" --arg n "$SCR_NOTICE" '
          (if $r != "" then {decision: "block", reason: $r} else {} end)
          + (if $n != "" then {systemMessage: $n} else {} end)' 2>/dev/null) || json=""
      else json=""; fi
    fi
    [ -z "$json" ] || printf '%s\n' "$json"
  fi
  exit 0
}
if [ "${MEGAVIBE_DISK_WATCH:-1}" != "0" ] && [ -x "$DW" ] &&
   command -v perl >/dev/null 2>&1; then
  SCR_RC=0   # one 8 s deadline for the whole probe (resolving roots, globbing, du); a timeout lets Stop pass
  SCR_ROW=$(perl -e '
    pipe(my $reader, my $writer) or exit 125;
    my $pid = fork; exit 125 unless defined $pid;
    if (!$pid) { setpgrp(0, 0) or exit 125; close $reader; open STDOUT, ">&", $writer or exit 125;
                 close $writer; exec @ARGV or exit 127 }
    close $writer;
    $SIG{ALRM} = sub {
      kill "TERM", -$pid; select(undef, undef, undef, 0.3);
      kill "KILL", -$pid; exit 124;
    };
    alarm 8; local $/; my $row = <$reader>; waitpid($pid, 0);
    my $status = $?; print $row if defined $row; exit($status & 127 ? 125 : $status >> 8);
  ' bash "$DW" scratch --kb "$SID" 2>/dev/null) || SCR_RC=$?
  SCR_KB=${SCR_ROW%%$'\t'*}; SCR_LINE=${SCR_ROW#*$'\t'}; case "$SCR_KB" in ''|*[!0-9]*) SCR_KB=0 ;; esac
  SCR_ST=".agent/LOGS/.scratch-stopped.${SID}"
  if [ "$SCR_RC" -eq 3 ] && [ ! -L "$SCR_ST" ] &&
     { [ ! -e "$SCR_ST" ] || [ -f "$SCR_ST" ]; }; then
    SCR_LAST=$(cat "$SCR_ST" 2>/dev/null | tr -d ' \n'); case "$SCR_LAST" in ''|*[!0-9]*) SCR_LAST=0 ;; esac
    if [ "$SCR_KB" -ge $((SCR_LAST + 262144)) ]; then
      SCR_REASON="This session's own scratch is over its budget: ${SCR_LINE}. A round is not done while its copies exist. Remove what finished rounds and runs left (use scratch-own.sh list / clean-unit for session-owned temp entries and review-copy.sh remove for copies inside the session scratchpad). If something large must stay, move it to megavibe-deliverables/ or name it and its size in your report, then finish: this check does not repeat until the scratch grows another 256 MB."
    else
      SCR_REASON=""
    fi
  elif [ "$SCR_RC" -eq 0 ]; then
    rm -f ".agent/LOGS/.scratch-stopped.${SID}" 2>/dev/null || true   # a timed-out measurement (rc 124/142) keeps the latch
  fi
  # Incomplete measurements never certify recovery. Even when they cannot
  # establish an overage, make the uncertainty visible without blocking Stop.
  if [ "$SCR_RC" -eq 4 ] || { [ "$SCR_RC" -eq 3 ] &&
     [[ "$SCR_LINE" = *"measurement incomplete"* ]] && [ -z "$SCR_REASON" ]; }; then
    SCR_NOTICE="${SCR_LINE:-scratch: measurement incomplete}. Run disk-watch.sh scratch $SID for details; this reading does not establish that usage is under budget."
  fi
fi

[ "$BG_OFF" = 1 ] && emit_stop ""
[ "${VALID_INVENTORY:-false}" = true ] || emit_stop ""
# A heartbeat covers a task when another running command contains its ID or
# output path (including substrings). Build one Aho-Corasick reference index,
# then scan each command once. Two distinct owners per node suffice to exclude
# self references, without enumerating every task/command or substring match.
# Known limit: matching cost grows with the number of tracked tasks times the
# size of heartbeat text; above several thousand tracked tasks it can exceed
# the deadline, in which case coverage is reported unknown.
matching_pass() (
  # The supervisor gives this entire pipeline one process group. Keep nested
  # pipelines and process substitutions in it, including a slow recorded_tasks jq.
  set +m
  set -o pipefail
  printf '%s' "$INPUT" | jq -r --slurpfile st <(recorded_tasks) '
  [.background_tasks[] | select(.status == "running")] as $live |
  ($live | map({key: .id, value: true}) | from_entries) as $ids |
  ($st[0] | map(select((.id | type) == "string" and $ids[.id] == true)) |
    group_by(.id) | map({id: .[0].id, kind: .[0].kind,
      path: (max_by(.started).path // ""),
      started: (map(.started) | min), nudged: (map(.nudged) | max)})) as $base |
  (["M", ($live | map(.command // "" | if type == "string" then utf8bytelength else 0 end) | max // 0)] | @tsv),
  ($base[] | ["R", .id, .path, .started, .nudged, tojson] | @tsv),
  "B",
  ($live[] | ["C", .id, (.command // "" | if type == "string" then . else "" end)] | @tsv),
  "E"
  ' 2>/dev/null | LC_ALL=C awk -F "\t" -v now="$NOW" -v secs="$CHECK_SECS" '
  # Decode jq @tsv without interpreting literal backslash sequences twice.
  function decode(s,    out,pos,c) {
    out = ""
    while ((pos = index(s, "\\"))) {
      out = out substr(s,1,pos-1)
      c = substr(s,pos+1,1)
      if (c == "n") c = "\n"
      else if (c == "r") c = "\r"
      else if (c == "t") c = "\t"
      out = out c; s = substr(s,pos+2)
    }
    return out s
  }
  function remember(a,b,node,owner) {
    if (owner == "" || a[node] == owner || b[node] == owner) return
    if (a[node] == "") a[node] = owner
    else if (b[node] == "") b[node] = owner
  }
  function insert(s,owner,    node,i,c,key,child,chars,size) {
    if (length(s) > maxcommand) return 0
    node = 0; size = split(s,chars,"")
    if (size && (!shortest || size < shortest)) shortest = size
    for (i = 1; i <= size; i++) {
      c = chars[i]; alphabet[c] = 1; key = node SUBSEP c
      if (!(key in edge)) {
        child = ++nodes; edge[key] = child
        letter[child] = c; sibling[child] = first[node]; first[node] = child
      }
      node = edge[key]
    }
    if (s != "") remember(target1,target2,node,owner)
    return node
  }
  $1 == "M" { maxcommand = $2 }
  $1 == "R" {
    n++; id[n] = "id:" decode($2); path = decode($3)
    start[n] = $4; nudged[n] = $5; row[n] = decode($6)
    idnode[n] = insert(decode($2),id[n])
    pathnode[n] = insert(path,id[n])
  }
  $1 == "B" {
    # Breadth-first failure links also carry at most two target owners, so
    # recognizing a watcher costs O(1) at each command byte, even with overlap.
    for (child = first[0]; child; child = sibling[child]) {
      queue[++tail] = child
      roots[letter[child]] = child
    }
    # No reference crosses a character outside this alphabet. Native splitting
    # skips shell boilerplate and spans shorter than any possible reference.
    separators = "[^"
    for (c in alphabet) {
      if (index("\\]^[-", c)) separators = separators "\\"
      separators = separators c
    }
    separators = separators "]+"
    for (head = 1; head <= tail; head++) {
      node = queue[head]; f = failure[node] + 0
      if (f && target1[f] != "") {
        remember(target1,target2,node,target1[f])
        remember(target1,target2,node,target2[f])
      }
      for (child = first[node]; child; child = sibling[child]) {
        c = letter[child]; f = failure[node] + 0
        while (f && !((f SUBSEP c) in edge)) f = failure[f] + 0
        failure[child] = edge[f SUBSEP c] + 0
        queue[++tail] = child
      }
    }
  }
  $1 == "C" {
    if (!nodes) next
    owner = "id:" decode($2); cmd = decode($3); node = 0
    spans = split(cmd,parts,separators)
    for (part = 1; part <= spans; part++) {
      if (length(parts[part]) < shortest) continue
      node = 0; size = split(parts[part],chars,"")
      for (i = 1; i <= size; i++) {
        c = chars[i]
        while (node && !(child = edge[node SUBSEP c])) node = failure[node] + 0
        node = (node ? child : roots[c])
        if (node && target1[node] != "" && visited[node] != owner) {
          visited[node] = owner
          remember(seen1,seen2,node,owner)
          if (!watchers[owner] && ((target1[node] != "" && target1[node] != owner) ||
              (target2[node] != "" && target2[node] != owner))) watchers[owner] = 1
        }
      }
    }
  }
  $1 == "E" { complete = 1 }
  END {
    if (!complete) exit 1
    # Propagate occurrences to suffixes once, instead of walking all matched
    # references at every byte. Coverage is then two constant-time lookups.
    for (head = tail; head >= 1; head--) {
      node = queue[head]; f = failure[node] + 0
      if (f && seen1[node] != "") {
        remember(seen1,seen2,f,seen1[node]); remember(seen1,seen2,f,seen2[node])
      }
    }
    printf "{\"rows\":["
    for (i = 1; i <= n; i++) {
      a = idnode[i]; b = pathnode[i]; owner = id[i]
      covered = other(a,owner) || (b && other(b,owner))
      age = now - start[i]
      due = !covered && !watchers[owner] && age >= secs && now - nudged[i] >= secs
      printf "%s%s,\"age\":%.0f,\"due\":%s}", (i > 1 ? "," : ""),
        substr(row[i],1,length(row[i])-1), age, (due ? "true" : "false")
    }
    print "]}"
  }
  function other(node,owner) {
    return node && ((seen1[node] != "" && seen1[node] != owner) ||
           (seen2[node] != "" && seen2[node] != owner))
  }
  ' 2>/dev/null
)
# Bash 3.2 job control supplies process groups without GNU timeout or setsid.
# Kill the whole group, not only awk: slow jq/state reads must share the budget.
RESULT=$(
  [ "$BG_MATCH_DEADLINE_SECS" -gt 0 ] || exit 124
  set -m
  matching_pass &
  match_pid=$!
  (sleep "$BG_MATCH_DEADLINE_SECS"; kill -KILL -- "-$match_pid") &
  deadline_pid=$!
  wait "$match_pid"
  match_rc=$?
  kill -KILL -- "-$deadline_pid" 2>/dev/null || true
  wait "$deadline_pid" 2>/dev/null || true
  exit "$match_rc"
) 2>/dev/null
MATCH_RC=$?
if [ "$MATCH_RC" -eq 124 ] || [ "$MATCH_RC" -eq 137 ]; then
  LIVE_LIST=$(inventory) || LIVE_LIST="Live inventory could not be read."
  # A timeout never blocks Stop, consumes a nudge, or publishes partial coverage.
  SCR_NOTICE="${SCR_NOTICE}${SCR_NOTICE:+
}${SCR_REASON}${SCR_REASON:+
}Heartbeat coverage UNKNOWN: heartbeat coverage could not be checked in time (${BG_MATCH_DEADLINE_SECS}s deadline).
$LIVE_LIST"
  SCR_REASON=""
  emit_stop ""
fi
[ "$MATCH_RC" -eq 0 ] && [ -n "$RESULT" ] || emit_stop ""

if ! printf '%s' "$RESULT" | jq -e 'any(.rows[]; .due)' >/dev/null 2>&1; then
  printf '%s' "$RESULT" | jq -c '.rows[] | {id, path, kind, started, nudged}' > "$STATE.tmp.$$" 2>/dev/null \
    && mv -f "$STATE.tmp.$$" "$STATE" 2>/dev/null
  rm -f "$STATE.tmp.$$" 2>/dev/null
  emit_stop ""
fi

LIVE_LIST=$(inventory) || emit_stop ""
REPORT=".agent/LOGS/.background-reminder.$SID.txt"
[ ! -L "$REPORT" ] && { [ ! -e "$REPORT" ] || [ -f "$REPORT" ]; } || emit_stop ""
due_report() {
  printf '%s' "$RESULT" | jq -r --argjson limit "$1" '
    [.rows[] | select(.due)] |
    "Need a heartbeat (\(length)):",
    ((if $limit == 0 then . else .[:$limit] end)[] |
      "- \(.kind | tostring | .[:16]) task \(.id | gsub("[^A-Za-z0-9_-]"; "?") | .[:128]), \(.age / 60 | floor) min, no heartbeat" +
      (if (.path | type == "string" and startswith("/") and
        (test("(?i)key|token|secret|password|auth|bearer|://|[[:cntrl:]]") | not))
       then " — output: \(.path | .[:96])" else "" end))'
}
LIST=$(due_report 8 2>/dev/null) || emit_stop ""
(report_tmp=$(mktemp "$REPORT.tmp.XXXXXX") || exit 1
 trap 'rm -f "$report_tmp"' EXIT
 due_report 0 > "$report_tmp" && mv -f "$report_tmp" "$REPORT") 2>/dev/null || emit_stop ""
# Record the nudge before emitting it, so a crash between the two costs a
# nudge rather than repeating one.
printf '%s' "$RESULT" | jq -c --argjson now "$NOW" '.rows[] | if .due then .nudged = $now else . end | {id, path, kind, started, nudged}' > "$STATE.tmp.$$" 2>/dev/null \
  && mv -f "$STATE.tmp.$$" "$STATE" 2>/dev/null
rm -f "$STATE.tmp.$$" 2>/dev/null

REASON="$LIVE_LIST
$LIST
Full heartbeat list: $REPORT
For each: read the output now (tail -c 2000 for a bash task; for a subagent, wc -l and the last entry's tool names — never the whole transcript). Judge it against what the task is: a build at +0 growth is hung, an idle server at +0 is fine, repeating restart or traceback lines are a crashloop — act on that, do not keep waiting. Then arm a Monitor heartbeat on each (every ${BEAT_SECS}s: byte or entry delta plus tail) so the next check does not depend on you remembering, and report in one line per task. Silence is not success. (MEGAVIBE_BG_WATCH=0 switches this check off; MEGAVIBE_BG_CHECK_SECS sets the interval, 60–600.)"
emit_stop "$REASON"
