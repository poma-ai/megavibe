#!/usr/bin/env bash
# codex-job.sh: start one Codex WORK job (implementation, measurement, upload), with the
# allocation choices made explicit. Reviews keep using codex-review.sh.
#
# Why: a bare `codex exec` line makes it easy to launch every job on the strongest model at
# high effort, several in parallel, and burn a weekly window in an afternoon. This wrapper
# makes model and effort required arguments, asks for a reason before `high`, caps parallel
# jobs, shows both usage windows before the start, closes stdin, and appends a rule
# that the job must not type into other terminals or message other agent sessions. A job
# with a writable sandbox can otherwise `tmux send-keys` into a pane and its text arrives
# there as if the user had typed it.
#
# Usage:
#   scripts/codex-job.sh --model M --effort minimal|low|medium|high [--why "reason"]
#                        (--prompt "text" | --prompt-file FILE) [--cwd DIR] [--out FILE]
#                        [--log FILE] [--sandbox read-only|workspace-write|danger-full-access]
#                        [--max-parallel N] [--force] [--dry-run]
#
#   --effort high needs --why. Efforts above high are refused.
#   --max-parallel (default $MEGAVIBE_CODEX_JOBS_MAX or 2) counts live jobs started by this
#     script; --force starts anyway.
#   --sandbox defaults to workspace-write.
#   --out receives the job's final message (codex -o); --log receives stdout and stderr.
#   The script runs in the foreground: background it yourself, and watch it with
#   codex-progress.sh.
# Exit: the job's exit code; 2 bad arguments; 3 refused (parallel cap); 127 codex missing.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
MODEL="" EFFORT="" WHY="" PROMPT="" PFILE="" CWD="$PWD" OUT="" LOG="" SANDBOX="workspace-write"
MAX="${MEGAVIBE_CODEX_JOBS_MAX:-2}" FORCE=0 DRY=0
STATE="${MEGAVIBE_CODEX_JOBS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/megavibe/codex-jobs}"
die() { echo "codex-job: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --model) MODEL="${2:-}"; shift 2;;
    --effort) EFFORT="${2:-}"; shift 2;;
    --why) WHY="${2:-}"; shift 2;;
    --prompt) PROMPT="${2:-}"; shift 2;;
    --prompt-file) PFILE="${2:-}"; shift 2;;
    --cwd) CWD="${2:-}"; shift 2;;
    --out) OUT="${2:-}"; shift 2;;
    --log) LOG="${2:-}"; shift 2;;
    --sandbox) SANDBOX="${2:-}"; shift 2;;
    --max-parallel) MAX="${2:-}"; shift 2;;
    --force) FORCE=1; shift;;
    --dry-run) DRY=1; shift;;
    -h|--help) sed -n '2,27p' "$0"; exit 0;;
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
case "$SANDBOX" in read-only|workspace-write|danger-full-access) ;; *) die "bad --sandbox: $SANDBOX";; esac
case "$MAX" in ''|*[!0-9]*) die "--max-parallel must be a number";; esac
[ -d "$CWD" ] || die "--cwd is not a directory: $CWD"
if [ -n "$PFILE" ]; then [ -r "$PFILE" ] || die "cannot read --prompt-file $PFILE"; PROMPT=$(cat "$PFILE"); fi
[ -n "$PROMPT" ] || die "--prompt or --prompt-file is required"

RULE="Rule for this job: never type into a terminal multiplexer pane (no tmux send-keys, no screen stuff) and never message another agent session; write results and questions only to files."
FULL="$PROMPT

$RULE"

# Both usage windows, if the router is installed (informational; never blocks).
if [ -x "$HERE/usage-route.sh" ]; then
  for p in claude codex; do
    line=$(MEGAVIBE_ROUTER_PROVIDER=$p "$HERE/usage-route.sh" forecast 2>/dev/null | head -1)
    [ -n "$line" ] && echo "$line" | awk -F'|' '{printf "codex-job: usage %s %s%% used, %.1f points/day left (%s)\n",$1,$2,$11,$12}' >&2
  done
fi

mkdir -p "$STATE" || die "cannot create $STATE"
live=0
for f in "$STATE"/*.pid; do
  [ -e "$f" ] || continue
  pid=$(cat "$f" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then live=$((live+1)); else rm -f "$f"; fi
done
if [ "$live" -ge "$MAX" ] && [ "$FORCE" -eq 0 ]; then
  echo "codex-job: refused: $live jobs already running (cap $MAX); wait, or pass --force with a reason in --why" >&2
  exit 3
fi

cmd=(codex exec -m "$MODEL" -c "model_reasoning_effort=$EFFORT" -c approval_policy=never -s "$SANDBOX" --skip-git-repo-check -C "$CWD")
[ -n "$OUT" ] && cmd+=(-o "$OUT")
if [ "$DRY" -eq 1 ]; then printf 'codex-job: would run:'; printf ' %q' "${cmd[@]}"; printf ' <prompt %s chars>\n' "${#FULL}"; exit 0; fi
command -v codex >/dev/null 2>&1 || { echo "codex-job: codex not found" >&2; exit 127; }

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LEDGER="$STATE/jobs.jsonl"
jstr() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '; }
echo "codex-job: start model=$MODEL effort=$EFFORT sandbox=$SANDBOX${WHY:+ why=\"$WHY\"}" >&2
if [ -n "$LOG" ]; then "${cmd[@]}" "$FULL" < /dev/null > "$LOG" 2>&1 & else "${cmd[@]}" "$FULL" < /dev/null & fi
job=$!
echo "$job" > "$STATE/$job.pid"
printf '{"start":"%s","pid":%s,"model":"%s","effort":"%s","sandbox":"%s","cwd":"%s","why":"%s"}\n' \
  "$ts" "$job" "$(jstr "$MODEL")" "$EFFORT" "$SANDBOX" "$(jstr "$CWD")" "$(jstr "$WHY")" >> "$LEDGER"
wait "$job"; rc=$?
rm -f "$STATE/$job.pid"
printf '{"end":"%s","pid":%s,"rc":%s}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$job" "$rc" >> "$LEDGER"
exit "$rc"
