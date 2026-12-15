#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures.
_hook_error() {
  local msg="pr-review-overlap.sh failed at line $1: $2"
  echo "$msg" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — before a session reviews or comments on a pull request, say so when the
# same GitHub account already reviewed or commented on it recently: another session
# may be handling that pull request.
#
# Triggered by: PreToolUse (Bash). Advisory only: exit 0 always, never denies; the
# note goes to the model as additionalContext.
#
# Covered: literal gh pr review/comment shapes and gh api PR endpoints with a
# POST/PATCH/PUT method or a field/input flag. This is a bounded text heuristic,
# not shell parsing. See README for its intentional false positives and gaps.
# Once per session per resolved owner/repo#number, only after a successful check.
# All worker work shares a two-second force-kill deadline. Off:
# MEGAVIBE_OVERLAP_CHECK=0. Failures are silent and never block the command.

emit() {
  jq -n --arg msg "$1" --arg u "$2" \
    '{systemMessage: $u, hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $msg}}' 2>/dev/null || true
}
# Reduce text to a safe character set and length before it reaches the model. Characters, not
# bytes: letters, marks and digits of any script stay (jq works on Unicode code points, whatever the locale);
# control characters and shell punctuation go. A jq without regex support falls back to ASCII only.
clean() {
  local n=${2:-120} r
  r=$(printf '%s' "$1" | jq -Rrs --argjson n "$n" 'gsub("[^\\p{L}\\p{M}\\p{N} ._/:@+~(),;-]"; "") | .[0:$n]' 2>/dev/null) ||
    r=$(printf '%s' "$1" | LC_ALL=C tr -cd 'A-Za-z0-9._ /:@+~(),;-' | cut -c1-"$n")
  printf '%s' "$r"
}
absdir() {  # $1 path, relative to $BASE; prints the nearest existing directory
  local p=$1
  case "$p" in /*) ;; *) p="$BASE/$p" ;; esac
  while [ -n "$p" ] && [ ! -d "$p" ]; do p=${p%/*}; [ -n "$p" ] || p=/; done
  [ -n "$p" ] && (cd "$p" 2>/dev/null && pwd -P)
}

# ONE extended-mode regex on at most 8 KiB. Named lookaheads keep selector,
# repository and write-signal order independent without tokenizing shell text.
# A segment ends at a newline, ;, & or |, even inside quotes. Up to eight words
# may precede a PR selector. Body text is never interpreted or executed.
select_target() {
  local shape='
    (?:^|[;&|\n])[\t ]*gh[\t ]+
    (?![^;&|\n]*[\t ](?:--help|-h)(?=[\t ;&|\n]|$))
    (?:
      pr[\t ]+(?:review|comment)(?=[\t ;&|\n]|$)
      (?=(?:[\t ]+[^\s;&|]+){0,8}?[\t ]+
        (?<pr>[0-9]+|https?://[^/\s;&|]+/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+)
        (?=[\t ;&|\n]|$) | )
      (?=[^;&|\n]*?[\t ](?:-R[\t ]*|--repo[\t =]+)
        (?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?=[\t ;&|\n]|$) | )
    |
      api(?=[\t ])
      (?=[^;&|\n]*[\t ](?:
          (?:-X[\t ]*|--method[\t =]+)(?:POST|PATCH|PUT)(?=[\t ;&|\n]|$)
        | (?:-f|-F)(?=[^;&|\n])
        | (?:--field|--raw-field|--input)(?=[\t =])
      ))
      [^;&|\n]*?[\t ]/?repos/(?<api_repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/
      (?:pulls|issues)/(?<api_pr>[0-9]+)/(?:reviews|comments)/?(?=[\t ;&|\n]|$)
    )'
  {
    IFS= read -r -d '' PR
    IFS= read -r -d '' REPO
  } < <(printf '%s' "$COMMAND" | jq -Rrsj --arg shape "$shape" '
    first(capture($shape; "gx"))
    | (.pr // .api_pr // ""), "\u0000", (.repo // .api_repo // ""), "\u0000"
  ' 2>/dev/null)
}

# One atomic claim per resolved key. Only the parent claims after success;
# concurrent workers may both finish, but only one parent publishes a nudge.
marker() { printf '%s/.pr-overlap-prs.%s.d/%s' "$STATE" "$SID" "$1"; }

bounded() {  # bounded SECS CMD...: run with a time limit, or not at all when no limiter exists
  local secs=$1; shift
  local foreground=""
  # These read-only probes need no shutdown grace. Send KILL at the deadline:
  # some timeout implementations round a fractional kill-after up to a second.
  # Nested limiters must stay in the overall worker's process group, so its
  # deadline also kills children whose per-call deadline has not arrived yet.
  [ "${OVERLAP_WORKER:-0}" = 1 ] && foreground=--foreground
  if command -v timeout >/dev/null 2>&1; then timeout ${foreground:+$foreground} -s KILL -k 1 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout ${foreground:+$foreground} -s KILL -k 1 "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then perl -MPOSIX=setsid -e '
    my $nested = shift; my $secs = shift;
    my $pid = fork(); defined $pid or exit 125;
    if (!$pid) { if (!$nested) { setsid() >= 0 or exit 125; } exec @ARGV; exit 127; }
    $SIG{ALRM} = sub { kill 9, -$pid unless $nested; kill 9, $pid; waitpid($pid, 0); exit 124; };
    alarm $secs; waitpid($pid, 0); my $status = $?; alarm 0;
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
  ' "${OVERLAP_WORKER:-0}" "$secs" "$@"
  else return 124
  fi
}

pr_overlap() {
  local dir key raw login since out PR REPO
  select_target || return 0
  unset COMMAND
  dir=$(absdir .); [ -n "$dir" ] || return 0
  command -v gh >/dev/null 2>&1 || return 0

  local secs="${MEGAVIBE_OVERLAP_GH_TIMEOUT:-5}" login_file="$STATE/.pr-overlap-ghlogin.$SID"
  [[ "$secs" =~ ^[1-9][0-9]?$ ]] || secs=5
  login=$(cat "$login_file" 2>/dev/null) || login=""
  if [ -z "$login" ]; then
    login=$(cd "$dir" && bounded "$secs" gh api user --jq .login 2>/dev/null </dev/null) || return 0
    [[ "$login" =~ ^[A-Za-z0-9-]+(\[bot\])?$ ]] || return 0
  fi
  local args=(pr view)
  [ -n "$PR" ] && args+=("$PR")
  [ -n "$REPO" ] && args+=(-R "$REPO")
  raw=$(cd "$dir" && bounded "$secs" gh "${args[@]}" --json number,url,reviews,comments 2>/dev/null </dev/null) || return 0
  key=$(printf '%s' "$raw" | jq -er '
    .number as $n | .url
    | capture("^https://[^/]+/(?<owner>[A-Za-z0-9-]+)/(?<repo>[A-Za-z0-9_.-]+)/pull/(?<n>[0-9]+)$")
    | select((.n | tonumber) == $n)
    | "\(.owner | ascii_downcase)/\(.repo | ascii_downcase)#\(.n)"' 2>/dev/null) || return 0
  [ -d "$(marker "$key")" ] && return 0
  # Honor checked keys from the previous append-only marker format on upgrade.
  grep -Fxq -- "$key" "$STATE/.pr-overlap-prs.$SID" 2>/dev/null && return 0
  local hours="${MEGAVIBE_OVERLAP_HOURS:-6}"
  [[ "$hours" =~ ^[0-9]+$ ]] || hours=6
  since=$(( $(date +%s) - 10#$hours * 3600 ))
  out=$(printf '%s' "$raw" | jq -r --arg me "$login" --argjson since "$since" '
    def ts: (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601);
    ([(.reviews // [])[] | select(.author.login == $me and (.submittedAt | type) == "string")
        | {t: .submittedAt, what: ("submitted a review" + (if (.state // "") != "" then " (" + .state + ")" else "" end))}]
     + [(.comments // [])[] | select(.author.login == $me and (.createdAt | type) == "string")
        | {t: .createdAt, what: "commented"}])
    | map(. + {s: (.t | ts)}) | map(select(.s >= $since)) | sort_by(.s)
    | if length == 0 then empty
      else last as $l | "\($l.what) at \($l.t) (\(((now - $l.s) / 60) | floor) min ago; \(length) post(s) by this account in the window)" end' 2>/dev/null) || return 0
  # The parent publishes markers only after the entire worker finishes.
  printf '%s\n' "$key" "$login"
  [ -n "$out" ] || return 0
  local num url
  num=$(printf '%s' "$raw" | jq -r '.number // ""' 2>/dev/null) || num=""
  url=$(printf '%s' "$raw" | jq -r '.url // ""' 2>/dev/null) || url=""
  emit "[megavibe] PR overlap: your GitHub account ($(clean "$login" 40)) already $(clean "$out" 200) on pull request #$(clean "$num" 10) $(clean "$url" 160). Another session may be handling this PR. Unless that post was this session's own, ask the user or coordinate before posting another review or comment. Advisory only; the command is not blocked." \
    "megavibe: this account already posted on PR #$(clean "$num" 10) in the last $hours h"
}

# All lookups, including directory resolution, run inside one hard deadline.
# Buffer stdout and publish markers only after successful completion. A killed
# worker cannot print a partial nudge or leave a checked-PR marker.
if [ "${1:-}" = --pr-worker ]; then
  trap - ERR
  OVERLAP_WORKER=1
  pr_overlap
  exit $?
fi
OVERLAP_WORKER=0

[ "${MEGAVIBE_OVERLAP_CHECK:-1}" = 0 ] && exit 0
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

INPUT=$(head -c 65536)
# Cheap prefilter on the raw JSON: no gh invocation, nothing to check.
case "$INPUT" in
  *'gh '*) ;;
  *) exit 0 ;;
esac

# One JSON parse for the hook input, preserving empty fields and embedded newlines.
# NUL separators are read by bash, never placed in a shell variable.
{
  IFS= read -r -d '' TOOL_NAME
  IFS= read -r -d '' COMMAND
  IFS= read -r -d '' SESSION_ID
  IFS= read -r -d '' BASE
} < <(jq -j '[.tool_name, .tool_input.command, .session_id, .cwd]
  | .[] | (if type == "string" then . else "" end), "\u0000"' <<< "$INPUT" 2>/dev/null) || exit 0
[ "$TOOL_NAME" = Bash ] || exit 0
case "$COMMAND" in *'gh '*) ;; *) exit 0 ;; esac
# Bash 3.2 slices bytes in the C locale, including for non-ASCII bodies.
cap_command() { local LC_ALL=C; COMMAND=${COMMAND:0:8192}; }
cap_command
SID=${SESSION_ID:0:12}
case "$SID" in ''|.|..|*[!A-Za-z0-9._-]*) SID=default ;; esac
[ -n "$BASE" ] || BASE=$PWD
STATE=".agent/LOGS"
mkdir -p "$STATE" 2>/dev/null || exit 0
export STATE SID BASE COMMAND

result=$(bounded 2 /bin/bash "$0" --pr-worker 2>/dev/null) || exit 0
[ -n "$result" ] || exit 0
{
  IFS= read -r key
  IFS= read -r login
  message=$(cat)
} <<< "$result"
claim=$(marker "$key")
mkdir -p "${claim%/*}" 2>/dev/null || exit 0
mkdir "$claim" 2>/dev/null || exit 0
printf '%s\n' "$login" > "$STATE/.pr-overlap-ghlogin.$SID" 2>/dev/null || true
[ -z "$message" ] || printf '%s\n' "$message"
exit 0
