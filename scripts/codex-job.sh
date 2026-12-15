#!/usr/bin/env bash
# codex-job.sh: start one Codex WORK job (implementation, measurement, upload), with the
# allocation choices made explicit. Reviews keep using codex-review.sh.
#
# Why: a bare `codex exec` line makes it easy to launch every job on the strongest model at
# high effort, several in parallel, and burn a weekly window in an afternoon. This wrapper:
#  - makes model and effort required arguments, and asks for a reason before `high`;
#  - caps parallel jobs;
#  - shows both usage windows before the start;
#  - feeds the prompt on stdin (no argv limit, and no option parsing of the prompt);
#  - gives the job megavibe's allow-list environment (worker-env.sh);
#  - appends a rule that the job must not type into other terminals or message other agent
#    sessions. A job with a writable sandbox can otherwise `tmux send-keys` into a pane, and
#    its text arrives there as if the user had typed it.
#
# Usage:
#   scripts/codex-job.sh --model M --effort minimal|low|medium|high [--why "reason"]
#                        (--prompt "text" | --prompt-file FILE) [--cwd DIR] [--out FILE]
#                        [--log FILE] [--sandbox read-only|workspace-write|danger-full-access]
#                        [--max-parallel N] [--force] [--inherit-env] [--dry-run]
#
#   --effort high needs --why. Efforts above high are refused.
#   --max-parallel (default $MEGAVIBE_CODEX_JOBS_MAX or 2) counts live jobs started by this
#     script; --force starts anyway and needs --why.
#   --sandbox defaults to workspace-write.
#   --out receives the job's final message (codex -o); --log receives stdout and stderr.
#     Both are resolved against the caller's directory, not --cwd.
#   --inherit-env passes the caller's whole environment instead of the allow-list (for a job
#     that needs a credential from the environment); it is logged.
#   Runs in the foreground: background it yourself, and watch it with codex-progress.sh.
#   SIGTERM or SIGHUP to this script stops the job and records it as ended. SIGINT does the same
#     only in the foreground: bash starts background jobs with SIGINT ignored, and a script cannot
#     undo that. A SIGKILL of this script leaves the job running.
# Exit: the job's exit code. Before the job starts: 2 bad arguments, 3 refused (parallel cap),
#   4 cannot register or record the job, 127 codex missing.
set -u
umask 077
HERE=$(cd "$(dirname "$0")" && pwd)
MODEL="" EFFORT="" WHY="" PROMPT="" PFILE="" CWD="$PWD" OUT="" LOG="" SANDBOX="workspace-write"
MAX="${MEGAVIBE_CODEX_JOBS_MAX:-2}" FORCE=0 DRY=0 INHERIT=0
STATE="${MEGAVIBE_CODEX_JOBS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/megavibe/codex-jobs}"
die() { echo "codex-job: $*" >&2; exit 2; }
need() { [ "$2" -ge 2 ] || die "$1 needs a value"; }
abspath() { case "$1" in /*) printf '%s' "$1";; *) printf '%s/%s' "$PWD" "$1";; esac; }
while [ $# -gt 0 ]; do
  case "$1" in
    --model) need "$1" $#; MODEL=$2; shift 2;;
    --effort) need "$1" $#; EFFORT=$2; shift 2;;
    --why) need "$1" $#; WHY=$2; shift 2;;
    --prompt) need "$1" $#; PROMPT=$2; shift 2;;
    --prompt-file) need "$1" $#; PFILE=$2; shift 2;;
    --cwd) need "$1" $#; CWD=$2; shift 2;;
    --out) need "$1" $#; OUT=$(abspath "$2"); shift 2;;
    --log) need "$1" $#; LOG=$(abspath "$2"); shift 2;;
    --sandbox) need "$1" $#; SANDBOX=$2; shift 2;;
    --max-parallel) need "$1" $#; MAX=$2; shift 2;;
    --force) FORCE=1; shift;;
    --inherit-env) INHERIT=1; shift;;
    --dry-run) DRY=1; shift;;
    -h|--help) sed -n '2,35p' "$0"; exit 0;;
    *) die "unknown argument: $1";;
  esac
done
[ -n "$MODEL" ] || die "--model is required: pick the tier by the job's stakes (a small model for mechanical work)"
case "$EFFORT" in
  minimal|low|medium) ;;
  high) [ -n "$WHY" ] || die "--effort high needs --why: say why medium is not enough";;
  "") die "--effort is required (minimal|low|medium|high; medium is the default choice)";;
  *) die "effort '$EFFORT' refused: at most high";;
esac
[ "$FORCE" -eq 0 ] || [ -n "$WHY" ] || die "--force needs --why"
case "$SANDBOX" in read-only|workspace-write|danger-full-access) ;; *) die "bad --sandbox: $SANDBOX";; esac
case "$MAX" in ''|*[!0-9]*) die "--max-parallel must be a number";; esac
[ -d "$CWD" ] || die "--cwd is not a directory: $CWD"
if [ -n "$PFILE" ]; then [ -r "$PFILE" ] || die "cannot read --prompt-file $PFILE"; PROMPT=$(cat -- "$PFILE"); fi
[ -n "$(printf '%s' "$PROMPT" | tr -d '[:space:]')" ] || die "--prompt or --prompt-file is required"
command -v jq >/dev/null 2>&1 || die "jq is required (ledger)"

RULE="Rule for this job: never type into a terminal multiplexer pane (no tmux send-keys, no screen stuff) and never message another agent session; write results and questions only to files."

cmd=(codex exec -m "$MODEL" -c "model_reasoning_effort=$EFFORT" -c approval_policy=never -s "$SANDBOX" --skip-git-repo-check -C "$CWD")
[ -n "$OUT" ] && cmd+=(-o "$OUT")
cmd+=(-)   # the prompt comes on stdin
if [ "$DRY" -eq 1 ]; then printf 'codex-job: would run:'; printf ' %q' "${cmd[@]}"; printf ' < <prompt %s chars>\n' "${#PROMPT}"; exit 0; fi

# Both usage windows, if the router is installed (informational; never blocks).
if [ -f "$HERE/usage-route.sh" ]; then
  for p in claude codex; do
    line=$(MEGAVIBE_ROUTER_PROVIDER=$p bash "$HERE/usage-route.sh" forecast 2>/dev/null | head -1)
    [ -n "$line" ] && printf '%s\n' "$line" | awk -F'|' '{printf "codex-job: usage %s %s%% used, %.1f points/day left (%s)\n",$1,$2,$11,$12}' >&2
  done
fi
command -v codex >/dev/null 2>&1 || { echo "codex-job: codex not found" >&2; exit 127; }

env_prefix=()
if [ "$INHERIT" -eq 0 ]; then
  [ -f "$HERE/worker-env.sh" ] || die "worker-env.sh missing next to this script; refusing to pass the caller's environment (use --inherit-env on purpose, or run setup.sh)"
  # shellcheck source=worker-env.sh
  . "$HERE/worker-env.sh"
  mv_worker_env codex || exit 2
  env_prefix=("${MV_WORKER_ENV[@]}")
  cmd=("${cmd[0]}" "${cmd[1]}" "${MV_CODEX_POLICY[@]}" "${cmd[@]:2}")
else
  echo "codex-job: --inherit-env: the job gets the caller's whole environment" >&2
fi

mkdir -p "$STATE" || die "cannot create $STATE"
chmod 700 "$STATE" 2>/dev/null
LEDGER="$STATE/jobs.jsonl"
lock="$STATE/.lock" HAVE_LOCK=0 SLOT="" PF="" job=""
# Until the job runs, a signal or a failure releases what this run holds.
early_exit() { # rc
  [ "$HAVE_LOCK" -eq 1 ] && rm -rf "$lock"
  [ -n "$SLOT" ] && rm -f "$SLOT"
  [ -n "$PF" ] && rm -f "$PF"
  exit "$1"
}
trap 'early_exit 143' TERM; trap 'early_exit 130' INT; trap 'early_exit 129' HUP
fail4() { echo "codex-job: $*" >&2; early_exit 4; }

# A slot is a file named after this wrapper's pid: "PID STARTTIME". It counts while that pid lives
# with the same start time, so a reused pid does not hold a slot. If ps cannot report start times
# (a sandbox, a minimal container), identity falls back to the pid alone ("-"): a live pid then
# always counts, so the cap may over-count after pid reuse but never under-counts.
# Admission is serialised by a mkdir lock.
pstart() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'; }
MYSTART=$(pstart $$)
[ -n "$MYSTART" ] || { MYSTART="-"; echo "codex-job: ps gives no start time here; the cap counts live pids only" >&2; }
i=0
until mkdir "$lock" 2>/dev/null; do
  i=$((i+1))
  if [ "$i" -ge 100 ]; then
    lpid=$(cat "$lock/pid" 2>/dev/null)
    if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then die "lock $lock held by $lpid"; fi
    # a stale lock: only the waiter whose atomic rename succeeds removes it
    if mv "$lock" "$lock.stale.$$" 2>/dev/null; then rm -rf "$lock.stale.$$"; fi
    i=0; continue
  fi
  sleep 0.1
done
HAVE_LOCK=1
echo $$ > "$lock/pid" || fail4 "cannot write $lock/pid"
live=0
for f in "$STATE"/*.slot; do
  [ -e "$f" ] || continue
  spid="" sstart=""
  read -r spid sstart < "$f" 2>/dev/null
  if [ -z "$spid" ] || ! kill -0 "$spid" 2>/dev/null; then rm -f "$f"; continue; fi
  cur=$(pstart "$spid")
  if [ "$sstart" = "-" ] || [ -z "$cur" ] || [ "$cur" = "$sstart" ]; then live=$((live+1)); else rm -f "$f"; fi
done
if [ "$live" -ge "$MAX" ] && [ "$FORCE" -eq 0 ]; then
  echo "codex-job: refused: $live jobs already running (cap $MAX); wait, or pass --force with --why" >&2
  early_exit 3
fi
SLOT="$STATE/$$.slot"
printf '%s %s\n' "$$" "$MYSTART" > "$SLOT" || fail4 "cannot register $SLOT"
rm -rf "$lock"; HAVE_LOCK=0

PF=$(mktemp "$STATE/prompt.XXXXXX") || fail4 "cannot create the prompt file"
printf '%s\n\n%s\n' "$PROMPT" "$RULE" > "$PF" || fail4 "cannot write the prompt file"

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
jq -nc --arg start "$(ts)" --argjson pid $$ --arg model "$MODEL" --arg effort "$EFFORT" --arg sandbox "$SANDBOX" \
  --arg cwd "$CWD" --arg why "$WHY" --argjson inherit_env "$INHERIT" --argjson force "$FORCE" \
  '{start:$start,pid:$pid,model:$model,effort:$effort,sandbox:$sandbox,cwd:$cwd,why:$why,inherit_env:($inherit_env==1),force:($force==1)}' >> "$LEDGER" \
  || fail4 "cannot write the ledger $LEDGER"
echo "codex-job: start model=$MODEL effort=$EFFORT sandbox=$SANDBOX${WHY:+ why=\"$WHY\"}" >&2

finish() { # rc
  rm -f "$SLOT" "$PF"
  jq -nc --arg end "$(ts)" --argjson pid $$ --argjson rc "$1" '{end:$end,pid:$pid,rc:$rc}' >> "$LEDGER"
}
on_signal() { # rc
  trap '' TERM INT HUP
  if [ -n "$job" ] && kill -0 "$job" 2>/dev/null; then
    kill -TERM "$job" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$job" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$job" 2>/dev/null
  fi
  finish "$1"; exit "$1"
}
trap 'on_signal 143' TERM; trap 'on_signal 130' INT; trap 'on_signal 129' HUP

if [ -n "$LOG" ]; then
  ${env_prefix[@]+"${env_prefix[@]}"} "${cmd[@]}" < "$PF" > "$LOG" 2>&1 &
else
  ${env_prefix[@]+"${env_prefix[@]}"} "${cmd[@]}" < "$PF" &
fi
job=$!
wait "$job"; rc=$?
# a trapped signal interrupts wait; on_signal has exited by then
finish "$rc"
exit "$rc"
