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

[ "${MEGAVIBE_OVERLAP_CHECK:-1}" = 0 ] && exit 0
[ -d ".agent" ] || exit 0
command -v jq &>/dev/null || exit 0

INPUT=$(cat)
# Cheap prefilter on the raw JSON: nothing here can concern us without one of these.
case "$INPUT" in
  *git*|*'gh '*|*file_path*) ;;
  *) exit 0 ;;
esac

TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null || echo "")
COMMAND=""; FILE_PATH=""
# git, its global options (`-C DIR`, `-c K=V`, `--git-dir[=]DIR`, `--work-tree[=]DIR`, other flags), then the subcommand.
GIT_OPT='[[:space:]]+(-[cC][[:space:]]+[^[:space:];&|]+|--(git-dir|work-tree|namespace|exec-path|config-env)[[:space:]]+[^-[:space:];&|][^[:space:];&|]*|-[^[:space:];&|]+)'
GIT_RE="(^|[;&|(!{[:space:]])git($GIT_OPT)*[[:space:]]+(commit|worktree[[:space:]]+add)([[:space:];&|)]|\$)"
GH_PR_RE='(^|[;&|(!{[:space:]])gh[[:space:]]+pr[[:space:]]+(review|comment)([[:space:];&|)]|$)'
GH_API_RE='(^|[;&|(!{[:space:]])gh[[:space:]]+api[[:space:]]'
KIND=""
case "$TOOL_NAME" in
  Bash)
    COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
    [ -n "$COMMAND" ] || exit 0
    if [[ "$COMMAND" =~ $GH_PR_RE ]]; then KIND=pr
    elif [[ "$COMMAND" =~ $GH_API_RE ]]; then KIND=api
    elif [[ "$COMMAND" =~ $GIT_RE ]]; then KIND=repo
    else exit 0
    fi
    ;;
  Write|Edit|MultiEdit)
    FILE_PATH=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // ""' 2>/dev/null || echo "")
    [ -n "$FILE_PATH" ] || exit 0
    KIND=repo
    ;;
  *) exit 0 ;;
esac

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null || echo "")
SID=$(printf '%s' "${SESSION_ID:-default}" | cut -c1-12)
case "$SID" in ''|.|..|*[!A-Za-z0-9._-]*) SID="default" ;; esac
BASE=$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null || echo "")
[ -n "$BASE" ] && [ -d "$BASE" ] || BASE=$PWD
STATE=".agent/LOGS"
mkdir -p "$STATE" 2>/dev/null || exit 0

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
  while [ -n "$p" ] && [ ! -d "$p" ]; do p=$(dirname "$p"); done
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

# The PR selector of `gh pr review|comment`: the first word that is not a flag or a flag's value.
# Quote-aware through xargs; anything it cannot split (unbalanced quotes) means no selector.
pr_selector() {
  local toks tok skip=0
  toks=$(printf '%s' "$1" | sed -E 's/(&&|[|][|]|[;|&]).*$//' | xargs -n1 printf '%s\n' 2>/dev/null) || return 0
  while IFS= read -r tok; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$tok" in
      '') ;;
      -b|--body|-F|--body-file|-R|--repo|-T|--template) skip=1 ;;
      -*) ;;
      *) printf '%s' "$tok"; return 0 ;;
    esac
  done <<< "$toks"
}

common_dir() {  # absolute physical git common dir of directory $1, or nothing
  local c
  c=$(git -C "$1" rev-parse --git-common-dir 2>/dev/null) || return 1
  [ -n "$c" ] || return 1
  (cd "$1" 2>/dev/null && cd "$c" 2>/dev/null && pwd -P)
}

seen() { grep -Fxq -- "$2" "$1" 2>/dev/null; }
mark() { printf '%s\n' "$2" >> "$1" 2>/dev/null || true; }

bounded() {  # bounded SECS CMD...: run with a time limit, or not at all when no limiter exists
  local secs=$1; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"
  else return 124
  fi
}

# ---------------------------------------------------------------- repo overlap
repo_overlap() {
  local target common top dirs_file repos_file
  if [ -n "$FILE_PATH" ]; then target=$(absdir "$(dirname -- "$FILE_PATH")")
  else target=$(command_dir)
  fi
  [ -n "$target" ] || return 0
  dirs_file="$STATE/.overlap-dirs.$SID"
  seen "$dirs_file" "$target" && return 0
  command -v git >/dev/null 2>&1 || return 0
  if ! common=$(common_dir "$target"); then
    mark "$dirs_file" "$target"   # not a repository: git's answer, not a transient failure
    return 0
  fi
  repos_file="$STATE/.overlap-repos.$SID"
  seen "$repos_file" "$common" && { mark "$dirs_file" "$target"; return 0; }
  top=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || top=""
  [ -n "$top" ] && top=$(cd "$top" 2>/dev/null && pwd -P)

  local reg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions" f pid rec sid cwd name pstart lstart ccwd ctop branch where lines="" n=0
  for f in "$reg"/*.json; do
    [ -f "$f" ] || continue
    pid=$(basename "$f" .json)
    [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || continue
    [ "$pid" = "$PPID" ] && continue
    kill -0 "$pid" 2>/dev/null || continue
    rec=$(jq -r --argjson fp "$pid" 'select(type == "object" and .pid == $fp and (.cwd | type) == "string")
      | [(.sessionId // ""), .cwd, (.name // ""), (.procStart // "")] | @tsv' "$f" 2>/dev/null) || continue
    [ -n "$rec" ] || continue
    IFS=$'\t' read -r sid cwd name pstart <<< "$rec"
    [ -n "$SESSION_ID" ] && [ "$sid" = "$SESSION_ID" ] && continue
    [ -d "$cwd" ] || continue
    ccwd=$(common_dir "$cwd") || continue
    [ "$ccwd" = "$common" ] || continue
    if [ -n "$pstart" ]; then
      lstart=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//; s/ *$//') || lstart=""
      [ -z "$lstart" ] || [ "$lstart" = "$pstart" ] || continue
    fi
    ctop=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || ctop=""
    [ -n "$ctop" ] && ctop=$(cd "$ctop" 2>/dev/null && pwd -P)
    branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch="?"
    if [ -n "$top" ] && [ "$ctop" = "$top" ]; then
      where="SAME working tree: its uncommitted edits and yours mix"
    else
      where="separate worktree: files are isolated"
    fi
    n=$((n + 1))
    [ "$n" -le 5 ] || continue
    lines+=$'\n'"- pid $pid${name:+ \"$(clean "$name" 60)\"}, branch $(clean "$branch" 80), in $(clean "$(tildify "$cwd")") ($where)"
  done
  # Marked only once the scan has run to the end: an interrupted run checks again next time.
  mark "$dirs_file" "$target"; mark "$repos_file" "$common"
  [ "$n" -gt 0 ] || return 0
  [ "$n" -le 5 ] || lines+=$'\n'"- and $((n - 5)) more"
  emit "[megavibe] Repo overlap: $n other live Claude Code session(s) work in this repository ($(clean "$(tildify "${top:-$target}")")):$lines
Separate worktrees keep files apart, which is fine; the point is awareness. Commits, pushes, PR reviews and comments from the same GitHub account can still collide. If the other session may be on the same topic, coordinate (or ask the user) before reviewing, commenting, pushing or merging. Advisory only; said once per repository per session." \
    "megavibe: $n other live session(s) in this repository (once per session)"
}

# ------------------------------------------------------------------ PR overlap
pr_overlap() {
  local dir pr="" repo="" key re rest tok raw login since out
  dir=$(command_dir); [ -n "$dir" ] || return 0
  re='(-R|--repo)[[:space:]=]+([^[:space:];&|]+)'
  [[ "$COMMAND" =~ $re ]] && repo=$(unquote "${BASH_REMATCH[2]}")
  if [ "$KIND" = pr ]; then
    re='gh[[:space:]]+pr[[:space:]]+(review|comment)(.*)$'
    [[ "$COMMAND" =~ $re ]] || return 0
    rest=${BASH_REMATCH[2]}
    pr=$(pr_selector "$rest")   # empty: gh resolves the current branch's PR
  else
    re='repos/([^/[:space:]]+)/([^/[:space:]]+)/(pulls|issues)/([0-9]+)/(reviews|comments)'
    [[ "$COMMAND" =~ $re ]] || return 0
    pr=${BASH_REMATCH[4]}
    case "${BASH_REMATCH[1]}" in '{owner}'|':owner') ;; *) repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" ;; esac
    # gh api is a GET unless a method or a field says otherwise.
    local wre='(-X|--method)[[:space:]=]*(POST|PUT|PATCH)|(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=]|$)'
    local gre='(-X|--method)[[:space:]=]*GET'
    [[ "$COMMAND" =~ $wre ]] || return 0
    [[ "$COMMAND" =~ $gre ]] && return 0
  fi
  case "$pr$repo" in *'$'*|*'`'*) return 0 ;; esac
  command -v gh >/dev/null 2>&1 || return 0

  key="${repo:-$(tildify "$dir")}#${pr:-branch}"
  seen "$STATE/.overlap-prs.$SID" "$key" && return 0

  local secs="${MEGAVIBE_OVERLAP_GH_TIMEOUT:-5}" login_file="$STATE/.overlap-ghlogin.$SID"
  [[ "$secs" =~ ^[0-9]+$ ]] || secs=5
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

case "$KIND" in
  repo) repo_overlap ;;
  pr|api) pr_overlap ;;
esac
exit 0
