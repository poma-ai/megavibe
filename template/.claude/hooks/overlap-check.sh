#!/bin/bash
# DO NOT use set -e — this hook must be resilient to transient failures.
_hook_error() {
  local msg="overlap-check.sh failed at line $1: $2"
  echo "$msg" >> "${HOME}/.megavibe/hook-errors.log" 2>/dev/null
  exit 0
}
trap '_hook_error ${LINENO:-?} "${BASH_COMMAND:-unknown}"' ERR
set -u

# Megavibe — tell a session when another session may be doing the same work.
#
# Triggered by: PreToolUse (Bash, Write|Edit|MultiEdit). Advisory only: exit 0
# always, never denies; the note goes to the model as additionalContext.
#
# 1. Repo overlap. On the first write into a git repository in this session (a
#    Write/Edit there, `git commit`, `git worktree add`), list the other LIVE
#    Claude Code sessions whose directory belongs to the same repository (same
#    `git rev-parse --git-common-dir`). Source: Claude Code's own session registry
#    (<config dir>/sessions/<pid>.json); live = pid alive and, where the record has
#    one, the same process start time (a reused pid is skipped). Said once per
#    session per repository; a separate worktree is named as such (files isolated,
#    reviews, pushes and comments from one account are not).
# 2. PR overlap. Before `gh pr review`, `gh pr comment`, or a `gh api` write to
#    pulls/<n>/reviews|comments or issues/<n>/comments, ask gh whether the
#    authenticated account already reviewed or commented on that pull request in
#    the last 6 hours. Once per session per pull request (a later call may be
#    this session's own earlier post). Each gh call is bounded; no gh, no network,
#    a timeout or unparsable output means silence.
#
# Unrelated commands exit before any parsing. Off: MEGAVIBE_OVERLAP_CHECK=0.
# Limits: a session's registry cwd is where it started, not where it has since
# cd'd; the repo check runs at the first write only, so a session that starts
# later in the same repository is not reported to this one (it hears about this
# one at its own first write).

emit() {
  jq -n --arg msg "$1" --arg u "$2" \
    '{systemMessage: $u, hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $msg}}' 2>/dev/null || true
}
# Reduce a name or path to a safe character set and length before it reaches the model. Characters, not
# bytes: letters, marks and digits of any script stay (jq works on Unicode code points, whatever the locale);
# control characters and shell punctuation go. A jq without regex support falls back to ASCII only.
clean() {
  local n=${2:-120} r
  r=$(printf '%s' "$1" | jq -Rrs --argjson n "$n" 'gsub("[^\\p{L}\\p{M}\\p{N} ._/:@+~(),;-]"; "") | .[0:$n]' 2>/dev/null) ||
    r=$(printf '%s' "$1" | LC_ALL=C tr -cd 'A-Za-z0-9._ /:@+~(),;-' | cut -c1-"$n")
  printf '%s' "$r"
}
tildify() { case "$1" in "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;; *) printf '%s' "$1" ;; esac; }
unquote() { local w=$1; w=${w#\"}; w=${w%\"}; w=${w#\'}; w=${w%\'}; case "$w" in "~"|"~/"*) w="$HOME${w#\~}" ;; esac; printf '%s' "$w"; }
absdir() {  # $1 path, relative to $BASE; prints the nearest existing directory
  local p=$1
  case "$p" in /*) ;; *) p="$BASE/$p" ;; esac
  while [ -n "$p" ] && [ ! -d "$p" ]; do p=${p%/*}; [ -n "$p" ] || p=/; done
  [ -n "$p" ] && (cd "$p" 2>/dev/null && pwd -P)
}

# Directory a command acts in, relative to the event's cwd: a leading literal `cd DIR &&`, then git's
# `-C DIR`, then `--work-tree DIR`, else `--git-dir DIR` (its parent when it is a `.git` directory).
command_dir() {
  local d="" c re_cd='^[[:space:]]*cd[[:space:]]+([^[:space:];&|]+)[[:space:]]*&&'
  local re_c='git[[:space:]](.*[[:space:]])?-C[[:space:]]+([^[:space:];&|]+)'
  local re_wt='git[[:space:]](.*[[:space:]])?--work-tree(=|[[:space:]]+)([^[:space:];&|]+)'
  local re_gd='git[[:space:]](.*[[:space:]])?--git-dir(=|[[:space:]]+)([^[:space:];&|]+)'
  [[ "$COMMAND" =~ $re_cd ]] && d=$(unquote "${BASH_REMATCH[1]}")
  if [ "$KIND" = repo ]; then
    join() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s' "${d:-.}/$1" ;; esac; }
    if [[ "$COMMAND" =~ $re_c ]]; then d=$(join "$(unquote "${BASH_REMATCH[2]}")"); fi
    if [[ "$COMMAND" =~ $re_wt ]]; then d=$(join "$(unquote "${BASH_REMATCH[3]}")")
    elif [[ "$COMMAND" =~ $re_gd ]]; then
      d=$(join "$(unquote "${BASH_REMATCH[3]}")")
      case "${d%/}" in */.git) d=$(dirname "${d%/}") ;; esac
    fi
  fi
  case "$d" in *'$'*|*'`'*) d="" ;; esac
  absdir "${d:-.}"
}

# A small literal-shell lexer. Quotes and escaped separators belong to their word;
# only unquoted separators start a command. Never evaluate command text. Unsupported
# shell syntax is skipped: this advisory need not understand a complete shell program.
select_command() {
  local text=$COMMAND ch quote="" word="" active=0 escape=0 i segment=""
  local words=()
  WORDS=(); KIND=""
  for ((i=0; i<=${#text}; i++)); do
    ch=${text:i:1}
    if [ "$escape" = 1 ]; then word+="$ch"; escape=0; continue; fi
    case "$quote" in
      "'") if [ "$ch" = "'" ]; then quote=""; else word+="$ch"; fi; continue ;;
      '"')
        case "$ch" in '"') quote="" ;; '\') escape=1 ;; *) word+="$ch" ;; esac
        continue ;;
    esac
    case "$ch" in
      "'"|'"') quote=$ch; active=1 ;;
      '\') escape=1; active=1 ;;
      ' '|$'\t'|$'\r'|$'\n'|';'|'&'|'|'|'')
        if [ "$active" = 1 ]; then words+=("$word"); word=""; active=0; fi
        case "$ch" in ' '|$'\t'|$'\r') continue ;; esac
        if [ "${#words[@]}" -gt 0 ]; then
          if [ "${words[0]}" = gh ]; then
            case "${words[1]:-} ${words[2]:-}" in
              'pr review'|'pr comment') KIND=pr ;;
              'api '*) KIND=api ;;
              *) [ "${words[1]:-}" = api ] && KIND=api ;;
            esac
          elif [ "${words[0]}" = git ]; then
            segment="${words[*]}"
            [[ "$segment" =~ $GIT_RE ]] && KIND=repo
          fi
          if [ -n "$KIND" ]; then WORDS=("${words[@]}"); return 0; fi
        fi
        words=() ;;
      '('|')'|'<'|'>'|'`') return 1 ;;
      *) word+="$ch"; active=1 ;;
    esac
  done
  return 1
}

repo_info() {  # One git call for the common directory, worktree root and branch.
  local raw c top
  raw=$(bounded 1 git -C "$1" rev-parse --git-common-dir --show-toplevel --abbrev-ref HEAD 2>/dev/null) || return $?
  { IFS= read -r c; IFS= read -r top; IFS= read -r INFO_BRANCH; } <<< "$raw" || return 1
  [ -n "$c" ] && [ -n "$top" ] || return 1
  INFO_COMMON=$(cd "$1" 2>/dev/null && cd "$c" 2>/dev/null && pwd -P) || return 1
  INFO_TOP=$(cd "$top" 2>/dev/null && pwd -P)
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
  [ "${REPO_WORKER:-0}" = 1 ] && foreground=--foreground
  if command -v timeout >/dev/null 2>&1; then timeout ${foreground:+$foreground} -s KILL -k 1 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout ${foreground:+$foreground} -s KILL -k 1 "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then perl -MPOSIX=setsid -e '
    my $nested = shift; my $secs = shift;
    my $pid = fork(); defined $pid or exit 125;
    if (!$pid) { if (!$nested) { setsid() >= 0 or exit 125; } exec @ARGV; exit 127; }
    $SIG{ALRM} = sub { kill 9, -$pid unless $nested; kill 9, $pid; waitpid($pid, 0); exit 124; };
    alarm $secs; waitpid($pid, 0); my $status = $?; alarm 0;
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
  ' "${REPO_WORKER:-0}" "$secs" "$@"
  else return 124
  fi
}

# ---------------------------------------------------------------- repo overlap
repo_overlap() {
  local target common top dirs_file repos_file
  if [ -n "$FILE_PATH" ]; then
    case "$FILE_PATH" in */*) target=${FILE_PATH%/*}; target=${target:-/} ;; *) target=. ;; esac
    target=$(absdir "$target")
  else target=$(command_dir)
  fi
  [ -n "$target" ] || return 0
  dirs_file="$STATE/.overlap-dirs.$SID"
  seen "$dirs_file" "$target" && return 0
  command -v git >/dev/null 2>&1 || return 0
  repo_info "$target" || return 1
  common=$INFO_COMMON; top=$INFO_TOP
  repos_file="$STATE/.overlap-repos.$SID"
  case "$target$common$top" in *$'\n'*) return 1 ;; esac
  # Only the parent publishes these cache entries, after the entire worker succeeds.
  printf '%s\n' "$target" "$common" "$top"
  seen "$repos_file" "$common" && return 0

  local reg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions" f pid rec sid cwd name pstart lstart ctop branch where rc fields lines="" n=0
  for f in "$reg"/*.json; do
    [ -f "$f" ] || continue
    pid=${f##*/}; pid=${pid%.json}
    [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || continue
    [ "$pid" = "$OWNER_PID" ] && continue
    kill -0 "$pid" 2>/dev/null || continue
    rec=$(bounded 1 jq -er --argjson fp "$pid" 'select(type == "object" and .pid == $fp and (.cwd | type) == "string")
      | [(.sessionId // ""), .cwd, (.name // ""), (.procStart // "")]
      | select(all(.[]; type == "string" and (contains("\n") | not))) | .[]' "$f" 2>/dev/null)
    rc=$?
    case "$rc" in 124|137) return 1 ;; 0) ;; *) continue ;; esac
    { IFS= read -r sid; IFS= read -r cwd; IFS= read -r name; IFS= read -r pstart; } <<< "$rec"
    [ -n "$SESSION_ID" ] && [ "$sid" = "$SESSION_ID" ] && continue
    # A missing/denied/empty process observation is not evidence of a live overlap.
    lstart=$(TZ=UTC LC_ALL=C bounded 1 ps -o lstart= -p "$pid" 2>/dev/null); rc=$?
    case "$rc" in 124|137) return 1 ;; 0) ;; *) continue ;; esac
    lstart="${lstart#"${lstart%%[![:space:]]*}"}"
    lstart="${lstart%"${lstart##*[![:space:]]}"}"
    [ -n "$lstart" ] || continue
    [ -z "$pstart" ] || [ "$lstart" = "$pstart" ] || continue
    [ -d "$cwd" ] || continue
    repo_info "$cwd"; rc=$?
    case "$rc" in 124|137) return 1 ;; 0) ;; *) continue ;; esac
    [ "$INFO_COMMON" = "$common" ] || continue
    ctop=$INFO_TOP; branch=$INFO_BRANCH
    if [ -n "$top" ] && [ "$ctop" = "$top" ]; then
      where="SAME working tree: its uncommitted edits and yours mix"
    else
      where="separate worktree: files are isolated"
    fi
    n=$((n + 1))
    [ "$n" -le 5 ] || continue
    fields=$(jq -nr --arg name "$name" --arg branch "$branch" --arg cwd "$(tildify "$cwd")" '
      def clean($n): gsub("[^\\p{L}\\p{M}\\p{N} ._/:@+~(),;-]"; "") | .[0:$n];
      ($name | clean(60)), ($branch | clean(80)), ($cwd | clean(120))' 2>/dev/null) || return 1
    { IFS= read -r name; IFS= read -r branch; IFS= read -r cwd; } <<< "$fields"
    lines+=$'\n'"- pid $pid${name:+ \"$name\"}, branch $branch, in $cwd ($where)"
  done
  [ "$n" -gt 0 ] || return 0
  [ "$n" -le 5 ] || lines+=$'\n'"- and $((n - 5)) more"
  emit "[megavibe] Repo overlap: $n other live Claude Code session(s) work in this repository ($(clean "$(tildify "${top:-$target}")")):$lines
Separate worktrees keep files apart, which is fine; the point is awareness. Commits, pushes, PR reviews and comments from the same GitHub account can still collide. If the other session may be on the same topic, coordinate (or ask the user) before reviewing, commenting, pushing or merging. Advisory only; said once per repository per session." \
    "megavibe: $n other live session(s) in this repository (once per session)"
}

# ------------------------------------------------------------------ PR overlap
pr_overlap() {
  local dir pr="" repo="" key re raw login since out
  dir=$(command_dir); [ -n "$dir" ] || return 0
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
      *) [ -n "$pr" ] || pr=$tok ;;
    esac
  done
  if [ "$KIND" = pr ]; then
    : # Empty selector lets gh resolve the current branch.
  else
    local api_command="${WORDS[*]}"
    re='repos/([^/[:space:]]+)/([^/[:space:]]+)/(pulls|issues)/([0-9]+)/(reviews|comments)'
    [[ "$api_command" =~ $re ]] || return 0
    pr=${BASH_REMATCH[4]}
    case "${BASH_REMATCH[1]}" in '{owner}'|':owner') ;; *) repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" ;; esac
    # gh api is a GET unless a method or a field says otherwise.
    local wre='(-X|--method)[[:space:]=]*(POST|PUT|PATCH)|(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=]|$)'
    local gre='(-X|--method)[[:space:]=]*GET'
    [[ "$api_command" =~ $wre ]] || return 0
    [[ "$api_command" =~ $gre ]] && return 0
  fi
  case "$pr$repo" in *'$'*|*'`'*) return 0 ;; esac
  command -v gh >/dev/null 2>&1 || return 0

  key="${repo:-$(tildify "$dir")}#${pr:-branch}"
  seen "$STATE/.overlap-prs.$SID" "$key" && return 0

  local secs="${MEGAVIBE_OVERLAP_GH_TIMEOUT:-5}" login_file="$STATE/.overlap-ghlogin.$SID"
  [[ "$secs" =~ ^[1-9][0-9]?$ ]] || secs=5
  login=$(cat "$login_file" 2>/dev/null) || login=""
  if [ -z "$login" ]; then
    login=$(cd "$dir" && bounded "$secs" gh api user --jq .login 2>/dev/null </dev/null) || return 0
    [[ "$login" =~ ^[A-Za-z0-9-]+(\[bot\])?$ ]] || return 0
    printf '%s\n' "$login" > "$login_file" 2>/dev/null || true
  fi
  local args=(pr view)
  [ -n "$pr" ] && args+=("$pr")
  [ -n "$repo" ] && args+=(-R "$repo")
  raw=$(cd "$dir" && bounded "$secs" gh "${args[@]}" --json number,url,reviews,comments 2>/dev/null </dev/null) || return 0
  local hours="${MEGAVIBE_OVERLAP_HOURS:-6}"
  [[ "$hours" =~ ^[0-9]+$ ]] || hours=6
  since=$(( $(date +%s) - hours * 3600 ))
  out=$(printf '%s' "$raw" | jq -r --arg me "$login" --argjson since "$since" '
    def ts: (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601);
    ([(.reviews // [])[] | select(.author.login == $me and (.submittedAt | type) == "string")
        | {t: .submittedAt, what: ("submitted a review" + (if (.state // "") != "" then " (" + .state + ")" else "" end))}]
     + [(.comments // [])[] | select(.author.login == $me and (.createdAt | type) == "string")
        | {t: .createdAt, what: "commented"}])
    | map(. + {s: (.t | ts)}) | map(select(.s >= $since)) | sort_by(.s)
    | if length == 0 then empty
      else last as $l | "\($l.what) at \($l.t) (\(((now - $l.s) / 60) | floor) min ago; \(length) post(s) by this account in the window)" end' 2>/dev/null) || return 0
  # Marked only after gh answered and the answer parsed: a failure or timeout checks again next time.
  mark "$STATE/.overlap-prs.$SID" "$key"
  [ -n "$out" ] || return 0
  local num url
  num=$(printf '%s' "$raw" | jq -r '.number // ""' 2>/dev/null) || num=""
  url=$(printf '%s' "$raw" | jq -r '.url // ""' 2>/dev/null) || url=""
  emit "[megavibe] PR overlap: your GitHub account ($(clean "$login" 40)) already $(clean "$out" 200) on pull request #$(clean "$num" 10) $(clean "$url" 160). Another session may be handling this PR. Unless that post was this session's own, ask the user or coordinate before posting another review or comment. Advisory only; the command is not blocked." \
    "megavibe: this account already posted on PR #$(clean "$num" 10) in the last $hours h"
}

# All discovery, including filesystem probes, runs inside one hard deadline.
# Buffer stdout and publish markers only after successful completion. A killed
# worker cannot print a partial nudge or leave a checked-repository marker.
if [ "${1:-}" = --repo-worker ]; then
  trap - ERR
  REPO_WORKER=1
  repo_overlap
  exit $?
fi
REPO_WORKER=0

[ "${MEGAVIBE_OVERLAP_CHECK:-1}" = 0 ] && exit 0
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

INPUT=""
IFS= read -r -d '' INPUT || true
# Cheap prefilter on the raw JSON: nothing here can concern us without one of these.
case "$INPUT" in
  *git*|*'gh '*|*file_path*) ;;
  *) exit 0 ;;
esac

# Fast cache probe: accept only literal, unescaped absolute paths and safe IDs.
# Ambiguous JSON/path spellings fall through to jq. Prefixes end at a slash so
# similarly named sibling repositories cannot share a marker.
STATE=".agent/LOGS"
re_sid='"session_id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9._-]+)"'
re_tool='"tool_name"[[:space:]]*:[[:space:]]*"(Write|Edit|MultiEdit)"'
re_path='"file_path"[[:space:]]*:[[:space:]]*"(/[^"\\]*)"'
if [[ "$INPUT" =~ $re_tool ]] && [[ "$INPUT" =~ $re_sid ]]; then
  fast_sid=${BASH_REMATCH[1]:0:12}
  if [[ "$INPUT" =~ $re_path ]]; then
    fast_path=${BASH_REMATCH[1]}
    case "$fast_path" in
      *'/../'*|*'/./'*|*'//'*|*$'\n'*) ;;
      *)
        if [ -f "$STATE/.overlap-prefixes.$fast_sid" ]; then
          while IFS= read -r prefix; do
            [ -n "$prefix" ] || continue
            case "$fast_path" in "$prefix"/*) exit 0 ;; esac
          done < "$STATE/.overlap-prefixes.$fast_sid"
        fi ;;
    esac
  fi
fi

# One JSON parse for the hook input, preserving empty fields and embedded newlines.
# NUL separators are read by bash, never placed in a shell variable.
{
  IFS= read -r -d '' TOOL_NAME
  IFS= read -r -d '' COMMAND
  IFS= read -r -d '' FILE_PATH
  IFS= read -r -d '' SESSION_ID
  IFS= read -r -d '' BASE
} < <(jq -j '[.tool_name, .tool_input.command, .tool_input.file_path, .session_id, .cwd]
  | .[] | (if type == "string" then . else "" end), "\u0000"' <<< "$INPUT" 2>/dev/null) || exit 0
SID=${SESSION_ID:0:12}
case "$SID" in ''|.|..|*[!A-Za-z0-9._-]*) SID=default ;; esac
[ -n "$BASE" ] || BASE=$PWD
GIT_OPT='[[:space:]]+(-[cC][[:space:]]+[^[:space:];&|]+|--(git-dir|work-tree|namespace|exec-path|config-env)[[:space:]]+[^-[:space:];&|][^[:space:];&|]*|-[^[:space:];&|]+)'
GIT_RE="(^|[;&|(!{[:space:]])git($GIT_OPT)*[[:space:]]+(commit|worktree[[:space:]]+add)([[:space:];&|)]|\$)"
KIND=""; WORDS=()
case "$TOOL_NAME" in
  Bash) [ -n "$COMMAND" ] && select_command || exit 0 ;;
  Write|Edit|MultiEdit) [ -n "$FILE_PATH" ] || exit 0; KIND=repo ;;
  *) exit 0 ;;
esac
mkdir -p "$STATE" 2>/dev/null || exit 0

case "$KIND" in
  repo)
    OWNER_PID=$PPID
    export STATE SID SESSION_ID BASE FILE_PATH COMMAND KIND OWNER_PID
    result=$(bounded 2 /bin/bash "$0" --repo-worker 2>/dev/null) || exit 0
    [ -n "$result" ] || exit 0
    {
      IFS= read -r target
      IFS= read -r common
      IFS= read -r top
      message=$(cat)
    } <<< "$result"
    mark "$STATE/.overlap-dirs.$SID" "$target"
    mark "$STATE/.overlap-repos.$SID" "$common"
    [ -z "$top" ] || mark "$STATE/.overlap-prefixes.$SID" "$top"
    [ -z "$message" ] || printf '%s\n' "$message"
    ;;
  pr|api) pr_overlap ;;
esac
exit 0
