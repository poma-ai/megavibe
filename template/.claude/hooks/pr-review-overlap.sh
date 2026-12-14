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
# Covered: `gh pr review`, `gh pr comment`, and `gh api` writes whose endpoint (the
# first non-flag argument after `gh api`) is repos/<o>/<r>/pulls/<n>/reviews|comments
# or repos/<o>/<r>/issues/<n>/comments. gh is asked whether the authenticated account
# reviewed or commented in the last 6 hours (MEGAVIBE_OVERLAP_HOURS). Once per session
# per resolved owner/repo#number, recorded only after a successful check (a later
# call may be this session's own earlier post). All work shares a two-second
# deadline with forced termination; each gh call also has its own limit. No gh, no
# network, a timeout or unparsable output means silence.
#
# Commands without "gh " exit before any parsing. Off: MEGAVIBE_OVERLAP_CHECK=0.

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

# Bounded literal words, not a shell interpreter. Skip commands over 1 KiB/64 words and
# unsupported quoting/expansion. Total input cost is linear; all regex work is
# on at most 1 KiB. Never evaluate command text. Sets WORDS (the gh invocation) and CMD_DIR.
select_command() {
  [ "${#COMMAND}" -le 1024 ] || return 1
  local text=$COMMAND word sep cd_dir=. nwords=0
  local word_re="^[[:blank:]]*(\"[^\"\$\`\\\\]*\"|'[^']*'|[^[:space:]\"'\$\`\\\\;&|()<>]+)"
  local sep_re='^[[:blank:]]*(&&|;|\|\||\||&|'$'\n'')'
  while [ -n "$text" ]; do
    WORDS=(); CMD_DIR=$cd_dir
    while [[ "$text" =~ $word_re ]]; do
      nwords=$((nwords + 1)); [ "$nwords" -le 64 ] || return 1
      word=${BASH_REMATCH[1]}; text=${text:${#BASH_REMATCH[0]}}
      # Adjacent quoted/unquoted fragments and escapes are intentionally skipped.
      case "$text" in ''|[[:space:]]*|';'*|'&'*|'|'*) ;; *) return 1 ;; esac
      case "$word" in
        \"*\"|\'*\') word=${word:1:${#word}-2} ;;
        '~'|'~/'*) word="$HOME${word#\~}" ;;
      esac
      WORDS+=("$word")
    done
    sep=""
    if [[ "$text" =~ $sep_re ]]; then
      sep=${BASH_REMATCH[1]}; text=${text:${#BASH_REMATCH[0]}}
    elif [[ "$text" =~ ^[[:space:]]*$ ]]; then text=""
    else return 1
    fi
    if [ "${WORDS[0]:-}" = cd ] && [ "${#WORDS[@]}" = 2 ] && [ "$sep" = '&&' ]; then
      case "${WORDS[1]}" in /*) cd_dir=${WORDS[1]} ;; *) cd_dir="$cd_dir/${WORDS[1]}" ;; esac
      continue
    fi
    if [ "${WORDS[0]:-}" = gh ]; then
      case "${WORDS[1]:-} ${WORDS[2]:-}" in
        'pr review'|'pr comment') KIND=pr; return 0 ;;
        'api '*) KIND=api; return 0 ;;
      esac
    fi
  done
  return 1
}

seen() { grep -Fxq -- "$2" "$1" 2>/dev/null; }
mark() { printf '%s\n' "$2" >> "$1" 2>/dev/null || true; }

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

# `gh api` arguments: the endpoint is the first non-flag argument; flags that take a value
# skip it. Sets API_ENDPOINT and API_WRITE (an explicit non-GET method, or a field/input flag).
parse_api() {
  local i tok skip="" method=""
  API_ENDPOINT=""; API_WRITE=0
  for ((i=2; i<${#WORDS[@]}; i++)); do
    tok=${WORDS[i]}
    if [ -n "$skip" ]; then
      [ "$skip" = method ] && method=$tok
      skip=""; continue
    fi
    case "$tok" in
      -X|--method) skip=method ;;
      -X?*) method=${tok#-X} ;;
      --method=*) method=${tok#*=} ;;
      -f|-F|--field|--raw-field|--input) API_WRITE=1; skip=value ;;
      --field=*|--raw-field=*|--input=*|-f?*|-F?*) API_WRITE=1 ;;
      -H|--header|-q|--jq|-t|--template|--hostname|--cache|-p|--preview) skip=value ;;
      -*) ;;
      *) [ -n "$API_ENDPOINT" ] || API_ENDPOINT=$tok ;;
    esac
  done
  method=$(printf '%s' "$method" | tr '[:lower:]' '[:upper:]')
  case "$method" in
    '') ;;
    GET|HEAD) API_WRITE=0 ;;
    *) API_WRITE=1 ;;
  esac
}

pr_overlap() {
  local dir pr="" repo="" key re raw login since out
  case "$CMD_DIR" in *'$'*|*'`'*) return 0 ;; esac
  dir=$(absdir "$CMD_DIR"); [ -n "$dir" ] || return 0
  if [ "$KIND" = pr ]; then
    local i skip="" tok
    for ((i=3; i<${#WORDS[@]}; i++)); do
      tok=${WORDS[i]}
      if [ -n "$skip" ]; then
        [ "$skip" = repo ] && repo=$tok
        skip=""; continue
      fi
      case "$tok" in
        -R|--repo) skip=repo ;;
        --repo=*) repo=${tok#*=} ;;
        -b|--body|-F|--body-file|-T|--template) skip=value ;;
        -*) ;;
        *) [ -n "$pr" ] || pr=$tok ;;   # empty selector: gh resolves the current branch's PR
      esac
    done
  else
    parse_api
    [ "$API_WRITE" = 1 ] || return 0
    re='^/?repos/([^/[:space:]]+)/([^/[:space:]]+)/(pulls|issues)/([0-9]+)/(reviews|comments)/?(\?.*)?$'
    [[ "$API_ENDPOINT" =~ $re ]] || return 0
    [ "${BASH_REMATCH[3]}/${BASH_REMATCH[5]}" = issues/reviews ] && return 0
    pr=${BASH_REMATCH[4]}
    case "${BASH_REMATCH[1]}" in '{owner}'|':owner') ;; *) repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" ;; esac
  fi
  case "$pr$repo" in *'$'*|*'`'*) return 0 ;; esac
  command -v gh >/dev/null 2>&1 || return 0

  local secs="${MEGAVIBE_OVERLAP_GH_TIMEOUT:-5}" login_file="$STATE/.pr-overlap-ghlogin.$SID"
  [[ "$secs" =~ ^[1-9][0-9]?$ ]] || secs=5
  login=$(cat "$login_file" 2>/dev/null) || login=""
  if [ -z "$login" ]; then
    login=$(cd "$dir" && bounded "$secs" gh api user --jq .login 2>/dev/null </dev/null) || return 0
    [[ "$login" =~ ^[A-Za-z0-9-]+(\[bot\])?$ ]] || return 0
  fi
  local args=(pr view)
  [ -n "$pr" ] && args+=("$pr")
  [ -n "$repo" ] && args+=(-R "$repo")
  raw=$(cd "$dir" && bounded "$secs" gh "${args[@]}" --json number,url,reviews,comments 2>/dev/null </dev/null) || return 0
  key=$(printf '%s' "$raw" | jq -er '
    .number as $n | .url
    | capture("^https://[^/]+/(?<owner>[^/]+)/(?<repo>[^/]+)/pull/(?<n>[0-9]+)$")
    | select((.n | tonumber) == $n)
    | "\(.owner | ascii_downcase)/\(.repo | ascii_downcase)#\(.n)"' 2>/dev/null) || return 0
  seen "$STATE/.pr-overlap-prs.$SID" "$key" && return 0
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
  WORDS=("${@:2}"); pr_overlap
  exit $?
fi
OVERLAP_WORKER=0

[ "${MEGAVIBE_OVERLAP_CHECK:-1}" = 0 ] && exit 0
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

INPUT=$(cat)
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
} < <(jq -j '[.tool_name, (.tool_input.command | if type == "string" and length <= 1024 then . else "" end), .session_id, .cwd]
  | .[] | (if type == "string" then . else "" end), "\u0000"' <<< "$INPUT" 2>/dev/null) || exit 0
[ "$TOOL_NAME" = Bash ] && [ -n "$COMMAND" ] || exit 0
SID=${SESSION_ID:0:12}
case "$SID" in ''|.|..|*[!A-Za-z0-9._-]*) SID=default ;; esac
[ -n "$BASE" ] || BASE=$PWD
STATE=".agent/LOGS"
KIND=""; WORDS=(); CMD_DIR=.
select_command || exit 0
mkdir -p "$STATE" 2>/dev/null || exit 0
export STATE SID BASE KIND CMD_DIR

result=$(bounded 2 /bin/bash "$0" --pr-worker "${WORDS[@]}" 2>/dev/null) || exit 0
[ -n "$result" ] || exit 0
{
  IFS= read -r key
  IFS= read -r login
  message=$(cat)
} <<< "$result"
mark "$STATE/.pr-overlap-prs.$SID" "$key"
printf '%s\n' "$login" > "$STATE/.pr-overlap-ghlogin.$SID" 2>/dev/null || true
[ -z "$message" ] || printf '%s\n' "$message"
exit 0
