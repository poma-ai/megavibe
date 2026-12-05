#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures.
trap 'exit 0' ERR
set -u

# Megavibe — tell the session when the disk is nearly full
# Triggered by: SessionStart (matchers: "startup|resume" and "compact"). The
# same check runs mid-session from log-tool-event.sh once per
# MEGAVIBE_DISK_CHECK_MINS minutes of tool activity (default 5).
#
# Warns below the free-space threshold (the larger of 40 GB and 15 percent of the volume; see
# scripts/disk-watch.sh). Scratch overages, incomplete measurements and retained data also report at healthy levels.
# Opt out: MEGAVIBE_DISK_WATCH=0.
# start-budget share: 1600
# start-budget format: plain stdout (streamed warning before diagnostics)

# Leave five seconds of margin under the registered 30-second hook timeout.
# All subprocesses share this budget, including the first reading and receipts.
DEADLINE=$((SECONDS + 25))
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0
command -v perl &>/dev/null || exit 0
[ "${MEGAVIBE_DISK_WATCH:-1}" = "0" ] && exit 0

SCRIPT="${HOME:-}/.megavibe/scripts/disk-watch.sh"
[ -x "$SCRIPT" ] || exit 0

# A subagent's SessionStart (agent_id set) must not probe or touch the parent's
# session state; on-compact.sh makes the same distinction.
INPUT=$(cat 2>/dev/null)
[ -n "$(printf '%s' "$INPUT" | jq -r '.agent_id // ""' 2>/dev/null)" ] && exit 0
SID_FULL=$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null)
# A subagent's payload may carry the parent's session_id and no agent_id; its
# transcript path tells (same guard as on-compact.sh).
[ -n "$SID_FULL" ] && case "$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)" in */"$SID_FULL"/subagents/agent-*.jsonl) exit 0 ;; esac
SID=$(printf '%s' "$SID_FULL" | cut -c1-12)
bounded() {
  local cap=$1 left=$((DEADLINE - SECONDS)); shift
  [ "$left" -gt 0 ] || return 124
  [ "$cap" -le "$left" ] || cap=$left
  perl -MPOSIX -e '
    $seconds = shift; $pid = fork; exit 125 unless defined $pid;
    if (!$pid) { POSIX::setpgid(0, 0); exec @ARGV or exit 127 }
    POSIX::setpgid($pid, $pid);
    # TERM lets nested disk-watch supervisors reap their own probe groups.
    my $reap = sub { kill "TERM", -$pid; select(undef, undef, undef, 0.3); kill "KILL", -$pid };
    $SIG{ALRM} = sub { $reap->(); waitpid($pid, 0); exit 124 };
    $SIG{TERM} = sub { $reap->(); waitpid($pid, 0); exit 143 };
    alarm $seconds; waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$cap" "$@"
}
LEVEL=$(bounded 10 bash "$SCRIPT" level 2>/dev/null) || LEVEL=UNKNOWN
case "$LEVEL" in OK|LOW|CRITICAL) ;; *) LEVEL=UNKNOWN ;; esac

# SessionStart accepts plain stdout as context. Stream it rather than buffering
# a JSON report: even a slow optional diagnostic cannot hide the urgent warning.
CONTEXT_LEFT=1600
emit() {
  printf '%s\n' "$1"
  CONTEXT_LEFT=$((CONTEXT_LEFT - ${#1} - 1))
}
if [ "$LEVEL" = LOW ] || [ "$LEVEL" = CRITICAL ]; then
  emit "## Low disk space ($LEVEL)"
  emit "disk: free space is $LEVEL. Managed worktrees, review copies and sweeps refuse critical disk or excessive Trash usage. Other commands receive disk warnings only."
  emit "Do not empty the Trash or delete files you did not create. Trash moves and snapshot-retained deletions do not establish free space. Review with trash-review.py status; only the user decides about emptying the Trash."
  emit "For long jobs, monitor disk-watch.sh watch. Bounded sizes and retained-data diagnostics follow."
fi
# Record only after the warning is delivered. A kill before delivery must leave
# the next periodic check free to warn again.
if [ -n "$SID" ] && [ "$LEVEL" != UNKNOWN ]; then
  mkdir -p .agent/LOGS 2>/dev/null
  printf '%s' "$LEVEL" > ".agent/LOGS/.disk-level.${SID}" 2>/dev/null || true
  touch ".agent/LOGS/.disk-stamp.${SID}" 2>/dev/null || true
fi
if [ -n "$SID_FULL" ] && [ -f "$(dirname "$SCRIPT")/project-storage.py" ]; then
  bounded 2 python3 "$(dirname "$SCRIPT")/project-storage.py" attach-session "$SID_FULL" 2>/dev/null || true
fi
CUT_NOTICE='[cut; full report: disk-watch.sh check]'
INCOMPLETE_NOTICE='disk: diagnostic incomplete (did not finish); run disk-watch.sh check before assuming no retained data.'
# Reserve both notices before any diagnostic: long successful output must never
# consume the room needed to disclose a later timeout. Include every newline.
REPORT_LEFT=$((CONTEXT_LEFT - ${#CUT_NOTICE} - ${#INCOMPLETE_NOTICE} - 2))
CUT=0 INCOMPLETE=0
report_text() {
  local out=$1
  if [ -n "$out" ]; then
    if [ "${#out}" -ge "$REPORT_LEFT" ]; then
      CUT=1
      [ "$REPORT_LEFT" -le 1 ] || printf '%s\n' "${out:0:REPORT_LEFT-1}"
      REPORT_LEFT=0
    else
      printf '%s\n' "$out"
      REPORT_LEFT=$((REPORT_LEFT - ${#out} - 1))
    fi
  fi
}
report() {
  local out rc=0
  out=$(bounded "$@" 2>/dev/null) || rc=$?
  # A timeout can still have useful partial output.
  report_text "$out"
  [ "$rc" = 0 ] || INCOMPLETE=1
}
# Check scratch before optional diagnostics can consume the time/text budget,
# including when free space is healthy or its reading failed.
if [ -n "$SID_FULL" ]; then
  SCR_RC=0
  SCR_OUT=$(bounded 8 bash "$SCRIPT" scratch --kb "$SID_FULL" 2>/dev/null) || SCR_RC=$?
  case "$SCR_RC" in
    3) report_text "Session scratch over budget: ${SCR_OUT#*$'\t'}" ;;
    4) report_text "${SCR_OUT#*$'\t'}. Run disk-watch.sh scratch $SID_FULL for details; usage is not known to be under budget." ;;
    0) ;;
    *) report_text 'scratch: measurement incomplete (probe failed or timed out); run disk-watch.sh scratch for details.' ;;
  esac
fi
if [ "$LEVEL" = LOW ] || [ "$LEVEL" = CRITICAL ]; then
  report 4 bash "$SCRIPT" footprint
  report 8 bash "$SCRIPT" check --space-only
fi
report 25 bash "$SCRIPT" hygiene
[ "$CUT" = 0 ] || printf '%s\n' "$CUT_NOTICE"
[ "$INCOMPLETE" = 0 ] || printf '%s\n' "$INCOMPLETE_NOTICE"
exit 0
