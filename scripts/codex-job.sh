#!/usr/bin/env bash
# codex-job.sh: start one Codex WORK job (implementation, measurement, upload), with the
# allocation choices made explicit. Reviews keep using codex-review.sh.
#
# Why: a bare `codex exec` line makes it easy to launch every job on the strongest model at
# high effort and burn a weekly window in an afternoon. This wrapper:
#  - makes model and effort required arguments, and asks for a reason before `high`;
#  - shows both usage windows before the start;
#  - feeds the prompt on stdin (no argv limit, and no option parsing of the prompt);
#  - gives the job megavibe's allow-list environment (worker-env.sh);
#  - appends a rule that the job must not type into other terminals or message other agent
#    sessions. A job with a writable sandbox can otherwise `tmux send-keys` into a pane, and
#    its text arrives there as if the user had typed it;
#  - records every start and end, with model, effort and reason, in a JSONL ledger.
# How many jobs run at once is the caller's judgement; the ledger and the usage line show it.
#
# Usage:
#   scripts/codex-job.sh --model M --effort minimal|low|medium|high [--why "reason"]
#                        (--prompt "text" | --prompt-file FILE) [--cwd DIR] [--out FILE]
#                        [--log FILE] [--sandbox read-only|workspace-write|danger-full-access]
#                        [--inherit-env] [--dry-run]
#
#   --effort high needs --why. Efforts above high are refused.
#   --sandbox defaults to workspace-write.
#   --out receives the job's final message (codex -o); --log receives stdout and stderr.
#     Both are resolved against the caller's directory, not --cwd.
#   --inherit-env passes the caller's whole environment instead of the allow-list (for a job
#     that needs a credential from the environment); it is logged. A token you set yourself is
#     part of that environment; the stored one the launcher put into its session is not passed.
#   Runs in the foreground: background it yourself, and watch it with codex-progress.sh.
#   The job runs in its own process group. SIGTERM or SIGHUP to this script stops that whole
#     group (codex and the commands it started) and records the end. SIGINT does the same only in
#     the foreground: bash starts background jobs with SIGINT ignored, and a script cannot undo
#     that. A SIGKILL of this script leaves the job running.
# Exit: the job's exit code. Before the job starts: 2 bad arguments, 4 cannot write the state
#   directory, prompt or ledger, 127 codex missing.
set -u
umask 077
HERE=$(cd "$(dirname "$0")" && pwd)
MODEL="" EFFORT="" WHY="" PROMPT="" PFILE="" CWD="$PWD" OUT="" LOG="" SANDBOX="workspace-write"
DRY=0 INHERIT=0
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
    --inherit-env) INHERIT=1; shift;;
    --dry-run) DRY=1; shift;;
    -h|--help) sed -n '2,36p' "$0"; exit 0;;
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
if [ -n "${MEGAVIBE_EFFORT_CAP:-}" ]; then _cap=$(bash "$HERE/effort-cap.sh" codex "$EFFORT") || _cap=""; [ "$_cap" != "$MEGAVIBE_EFFORT_CAP" ] || EFFORT=$_cap; fi
case "$SANDBOX" in read-only|workspace-write|danger-full-access) ;; *) die "bad --sandbox: $SANDBOX";; esac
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
  # The launcher's stored fallback token (marked by it) is its session's, not the caller's.
  if [ "${MEGAVIBE_OAUTH_TOKEN_SOURCE:-}" = fallback ]; then
    unset CLAUDE_CODE_OAUTH_TOKEN MEGAVIBE_OAUTH_TOKEN_SOURCE
  fi
fi

fail4() { echo "codex-job: $*" >&2; [ -n "${PF:-}" ] && rm -f "$PF"; exit 4; }
mkdir -p "$STATE" 2>/dev/null || fail4 "cannot create $STATE"
chmod 700 "$STATE" 2>/dev/null || fail4 "cannot restrict $STATE to its owner"
LEDGER="$STATE/jobs.jsonl"
PF=""
trap 'fail4 "stopped before the job started"' TERM INT HUP
PF=$(mktemp "$STATE/prompt.XXXXXX") || fail4 "cannot create the prompt file"
printf '%s\n\n%s\n' "$PROMPT" "$RULE" > "$PF" || fail4 "cannot write the prompt file"

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
jq -nc --arg start "$(ts)" --argjson pid $$ --arg model "$MODEL" --arg effort "$EFFORT" --arg sandbox "$SANDBOX" \
  --arg cwd "$CWD" --arg why "$WHY" --argjson inherit_env "$INHERIT" \
  '{start:$start,pid:$pid,model:$model,effort:$effort,sandbox:$sandbox,cwd:$cwd,why:$why,inherit_env:($inherit_env==1)}' >> "$LEDGER" \
  || fail4 "cannot write the ledger $LEDGER"
echo "codex-job: start model=$MODEL effort=$EFFORT sandbox=$SANDBOX${WHY:+ why=\"$WHY\"}" >&2

job="" ended=0
finish() { # rc
  [ "$ended" -eq 1 ] && return; ended=1
  rm -f "$PF"
  jq -nc --arg end "$(ts)" --argjson pid $$ --argjson rc "$1" '{end:$end,pid:$pid,rc:$rc}' >> "$LEDGER" 2>/dev/null
}
on_signal() { # rc
  trap '' TERM INT HUP
  if [ -n "$job" ] && kill -0 "$job" 2>/dev/null; then
    kill -TERM -- "-$job" 2>/dev/null || kill -TERM "$job" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$job" 2>/dev/null || break; sleep 0.5; done
    kill -KILL -- "-$job" 2>/dev/null || kill -KILL "$job" 2>/dev/null
  fi
  finish "$1"; exit "$1"
}
trap 'on_signal 143' TERM; trap 'on_signal 130' INT; trap 'on_signal 129' HUP

# set -m gives the background job its own process group (pgid = its pid), so a signal can reach
# everything codex started, not only codex itself.
set -m
if [ -n "$LOG" ]; then
  ${env_prefix[@]+"${env_prefix[@]}"} "${cmd[@]}" < "$PF" > "$LOG" 2>&1 &
else
  ${env_prefix[@]+"${env_prefix[@]}"} "${cmd[@]}" < "$PF" &
fi
job=$!
set +m
wait "$job"; rc=$?
finish "$rc"
exit "$rc"
