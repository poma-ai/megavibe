#!/bin/bash
# /bin/bash tests/overlap-check.test.sh — overlap-check.sh: other live sessions in the same repository,
# and this account's recent posts on a pull request. Fixtures only: scratch HOME, a scratch Claude session
# registry (CLAUDE_CONFIG_DIR), throwaway git repos, `sleep` processes as live sessions, stub gh and ps on PATH.
# Nothing touches the network.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOK="$REPO/template/.claude/hooks/overlap-check.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/overlap-check.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do { kill "$p"; wait "$p"; } 2>/dev/null; done;rm -rf "$T"; }
trap cleanup EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; [ -n "${o:-}" ] && printf '  output: %s\n' "$o"; fi; }

export HOME="$T/home" CLAUDE_CONFIG_DIR="$T/claude"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset MEGAVIBE_OVERLAP_CHECK MEGAVIBE_OVERLAP_HOURS MEGAVIBE_OVERLAP_GH_TIMEOUT
mkdir -p "$HOME/.megavibe" "$CLAUDE_CONFIG_DIR/sessions" "$T/bin"
# Process identity is deterministic even when the host sandbox denies ps.
cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
[ "${PS_FAIL:-0}" = 1 ] && exit 1
[ "${PS_EMPTY:-0}" = 1 ] && exit 0
printf '  Mon Jan  1 00:00:00 2024  \n'
EOF
chmod +x "$T/bin/ps"
export PATH="$T/bin:$PATH"
export REAL_GIT; REAL_GIT=$(command -v git)
cat > "$T/bin/git" <<'EOF'
#!/bin/bash
case "${GIT_DELAY_MODE:-}" in
  all) sleep 0.6 ;;
  other) case "$*" in *repoA-wt*) sleep 4 ;; esac ;;
  late)
    case "$*" in
      *repoA-wt*) trap '' TERM; sleep 4 ;;
      *) sleep 0.7 ;;
    esac ;;
  fail) exit 1 ;;
esac
exec "$REAL_GIT" "$@"
EOF
chmod +x "$T/bin/git"
git config --global user.email "dev@example.test"; git config --global user.name dev   # EXAMPLE: fixture
git config --global init.defaultBranch main
mkrepo() { git init -q "$1" && git -C "$1" commit -q --allow-empty -m init; }
mkrepo "$T/repoA"; mkrepo "$T/repoB"; mkrepo "$T/repoC"
git -C "$T/repoA" worktree add -q -b topic "$T/repoA-wt" 2>/dev/null
P="$T/proj"; mkdir -p "$P/.agent/LOGS"   # the session's own megavibe project

live() { sleep 600 & PIDS+=("$!"); LAST=$!; }
register() {  # register PID SESSION CWD NAME [PROCSTART]
  jq -nc --argjson pid "$1" --arg sid "$2" --arg cwd "$3" --arg name "$4" --arg ps "${5-Mon Jan  1 00:00:00 2024}" \
    '{pid: $pid, sessionId: $sid, cwd: $cwd, name: $name, kind: "interactive"} + (if $ps == "" then {} else {procStart: $ps} end)' \
    > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}
write_ev() { jq -nc --arg s "$1" --arg f "$2" --arg c "$P" '{session_id: $s, cwd: $c, tool_name: "Write", tool_input: {file_path: $f, content: "x"}}'; }
bash_ev() { jq -nc --arg s "$1" --arg cmd "$2" --arg c "$P" '{session_id: $s, cwd: $c, tool_name: "Bash", tool_input: {command: $cmd}}'; }
run() { (cd "${RUN_DIR:-$P}" && /bin/bash "$HOOK"); }   # the shebang's shell (3.2 on macOS)
ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null; }

# Sessions: L1 live in repoA's second worktree, D dead in repoB, L2 live in repoA's main tree,
# OWN live but carrying this session's id, STALE live with a process start that does not match.
live; L1=$LAST; register "$L1" other-1 "$T/repoA-wt" "worker one"
( exit 0 ) & D=$!; wait "$D"; register "$D" other-dead "$T/repoB" ghost

# ---------------------------------------------------------------- repo overlap
o=$(write_ev s1 "$T/repoA/new-dir/file.txt" | run | ctx)
check 'same repo, other live session in a separate worktree: nudge names it' \
  '[[ "$o" == *"Repo overlap: 1 other live"* && "$o" == *"pid $L1 \"worker one\", branch topic"* && "$o" == *"separate worktree: files are isolated"* ]]'
o=$(write_ev s1 "$T/repoA/other.txt" | run | ctx)
check 'second write in the same repo and session: silent' '[ -z "$o" ]'
o=$(bash_ev s1 "git -C $T/repoA-wt commit -m x" | run | ctx)
check 'commit from another worktree of the same repo, same session: silent (once per repo)' '[ -z "$o" ]'

o=$(write_ev s2 "$T/repoB/f.txt" | run | ctx)
check 'only a dead pid registered in the repo: silent' '[ -z "$o" ]'
o=$(write_ev s3 "$T/repoC/f.txt" | run | ctx)
check 'different repo from the live session: silent' '[ -z "$o" ]'
o=$(write_ev s3b "$T/elsewhere/f.txt" | run | ctx)
check 'not a git repository: silent' '[ -z "$o" ]'

live; L2=$LAST; register "$L2" other-2 "$T/repoA" "main tree"
live; OWN=$LAST; register "$OWN" s4 "$T/repoA" me
live; STALE=$LAST; register "$STALE" other-stale "$T/repoA" stale "Thu Jan  1 00:00:00 2004"
o=$(bash_ev s4 "cd $T/repoA && git add -A && git commit -m wip" | run | ctx)
check 'git commit in the main tree: both live sessions, the same tree flagged' \
  '[[ "$o" == *"Repo overlap: 2 other live"* && "$o" == *"pid $L2 \"main tree\", branch main"* && "$o" == *"SAME working tree"* && "$o" == *"pid $L1 "* ]]'
check 'own session id and a reused pid (start time mismatch) are not listed' '[[ "$o" != *"pid $OWN "* && "$o" != *"pid $STALE "* ]]'
o=$(bash_ev s5 "git -C $T/repoB worktree add ../wt2 -b x" | run | ctx)
check 'worktree add in a repo with no live session: silent' '[ -z "$o" ]'
o=$(bash_ev s6 "git -C $T/repoA worktree add $T/wt3 -b y" | run | ctx)
check 'worktree add in a repo with live sessions: nudge (another session sees s4 too)' '[[ "$o" == *"Repo overlap: 3 other live"* && "$o" == *"pid $OWN \"me\""* ]]'

# C1: a relative command resolves against the event's cwd, not the hook process's directory.
o=$(jq -nc --arg c "$T/repoA-wt" '{session_id: "c1", cwd: $c, tool_name: "Bash", tool_input: {command: "git commit -m x"}}' | run | ctx)
check 'C1: relative git commit is placed by the event cwd' '[[ "$o" == *"Repo overlap: 3 other live"* ]]'
# C4: repository options before the subcommand.
o=$(bash_ev c4a "git --git-dir=$T/repoA/.git --work-tree=$T/repoA commit -m x" | run | ctx)
check 'C4: git --git-dir=... --work-tree=... commit' '[[ "$o" == *"Repo overlap"* ]]'
o=$(bash_ev c4b "git --git-dir $T/repoA/.git commit -m x" | run | ctx)
check 'C4: git --git-dir DIR commit (separate value)' '[[ "$o" == *"Repo overlap"* ]]'
o=$(bash_ev c4c "git -C $T/repoA -c core.hooksPath=/dev/null commit -m x" | run | ctx)
check 'C4: git -C dir -c k=v commit' '[[ "$o" == *"Repo overlap"* ]]'
o=$(bash_ev c4d "git --no-pager -C $T/repoC commit -m x" | run | ctx)
check 'C4: other repo through options stays silent' '[ -z "$o" ]'
# Directory flags belong only to the selected git invocation, before its subcommand.
for flag in "-C $T/repoA" "--git-dir=$T/repoA/.git" "--work-tree=$T/repoA"; do
  o=$(bash_ev dir-quote "git -C $T/repoB commit -m 'mention git $flag'" | run | ctx)
  check "quoted $flag cannot redirect discovery" '[ -z "$o" ]'
  o=$(bash_ev dir-later "git -C $T/repoB commit -m x; git $flag status" | run | ctx)
  check "later $flag cannot redirect discovery" '[ -z "$o" ]'
  rm -f "$P/.agent/LOGS"/.overlap-*.dir-quote "$P/.agent/LOGS"/.overlap-*.dir-later
done
o=$(write_ev env-write "$T/repoB/file.txt" | GIT_DIR="$T/repoA/.git" GIT_WORK_TREE="$T/repoA" run | ctx)
check 'inherited git environment cannot redirect a Write' '[ -z "$o" ]'
o=$(bash_ev env-bash "git -C $T/repoB commit -m x" | GIT_DIR="$T/repoA/.git" GIT_WORK_TREE="$T/repoA" run | ctx)
check 'inherited git environment cannot redirect Bash discovery' '[ -z "$o" ]'
o=$(bash_ev env-explicit "GIT_DIR=$T/repoA/.git GIT_WORK_TREE=$T/repoA git commit -m x" | GIT_DIR="$T/repoB/.git" run | ctx)
check 'literal command git environment still selects its repository' '[[ "$o" == *"Repo overlap"* ]]'
o=$(bash_ev dir-split "git --git-dir=$T/repoA/.git --work-tree=$T/repoB commit -m x" | run | ctx)
check 'explicit git directory determines repository even with another work tree' '[[ "$o" == *"Repo overlap"* ]]'
o=$(bash_ev dir-cache "git --git-dir=$T/repoA/.git --work-tree=$T/repoA commit -m x" | run | ctx)
o=$(bash_ev dir-cache "git --git-dir=$T/repoB/.git --work-tree=$T/repoB commit -m x" | run | ctx)
check 'explicit overrides in one cwd do not share a directory cache' '[ -z "$o" ] && grep -Fxq "$T/repoB/.git" "$P/.agent/LOGS/.overlap-repos.dir-cache"'
# C20: UTF-8 names survive; control characters do not.
live; U=$LAST; register "$U" other-u "$T/repoA" "$(printf '\303\251quipe \342\200\224 tab\001')"
o=$(write_ev c20 "$T/repoA/u.txt" | run | ctx)
check 'C20: UTF-8 name kept, control character dropped' '[[ "$o" == *"pid $U \"équipe  tab\""* ]]'

o=$(write_ev s7 "$T/repoA/f.txt" | MEGAVIBE_OVERLAP_CHECK=0 run | ctx)
check 'MEGAVIBE_OVERLAP_CHECK=0: silent' '[ -z "$o" ]'
mkdir -p "$T/noagent"
o=$(write_ev s8 "$T/repoA/f.txt" | RUN_DIR="$T/noagent" run | ctx)
check 'outside a megavibe project: silent' '[ -z "$o" ]'

# Regression: empty names must not move procStart into the name column.
register "$STALE" other-stale "$T/repoA" "" "Thu Jan  1 00:00:00 2004"
o=$(write_ev unnamed "$T/repoA/f.txt" | run | ctx)
check 'unnamed reused PID is excluded' '[[ "$o" != *"pid $STALE "* ]]'
register "$STALE" other-stale "$T/repoA" ""
o=$(write_ev unnamed-live "$T/repoA/f.txt" | run | ctx)
check 'unnamed live PID keeps its start time out of the label' '[[ "$o" == *"pid $STALE, branch main"* && "$o" != *"2024"* ]]'
register "$STALE" other-stale "$T/repoA" "stale" "Thu Jan  1 00:00:00 2004"
o=$(write_ev denied "$T/repoA/f.txt" | PS_FAIL=1 run | ctx)
check 'denied ps is silent' '[ -z "$o" ]'
o=$(write_ev emptyps "$T/repoA/f.txt" | PS_EMPTY=1 run | ctx)
check 'empty ps is silent' '[ -z "$o" ]'

# An overall deadline covers many individually quick calls and foreign directories.
now_ms() { python3 -c 'import time; print(int(time.monotonic() * 1000))'; }
# Time only the hook; fixture jq and a second Python startup are not hook cost.
timed_run() {
  local result
  result=$(python3 - "$HOOK" "$P" "$1" <<'PYTIME'
import subprocess, sys, time
start = time.monotonic()
try:
    p = subprocess.run(['/bin/bash', sys.argv[1]], cwd=sys.argv[2], input=sys.argv[3], text=True, capture_output=True, timeout=6)
except subprocess.TimeoutExpired:
    print(6000)
    sys.exit(0)
print(int((time.monotonic() - start) * 1000))
sys.stdout.write(p.stdout)
assert p.returncode == 0, 'advisory hook returned a failure'
PYTIME
)
  { IFS= read -r elapsed; IFS= read -r -d '' o || true; } <<< "$result"
}
# Keep the regression bounded even against the old quadratic lexer.
ev=$(bash_ev long-bash "$(python3 -c 'print("git status # " + "x" * (65536 - 13))')")
timed_run "$ev"
printf '64 KB Bash command: %s ms\n' "$elapsed"
check '64 KB Bash command returns in under 200 ms' '[ "$elapsed" -lt 200 ] && [ -z "$o" ]'
ev=$(bash_ev many-words "$(python3 -c 'print("git status " + "x " * 500)')")
timed_run "$ev"
check "1 KB of short words is cheap (${elapsed}ms)" '[ "$elapsed" -lt 200 ] && [ -z "$o" ]'
for mode in all other late; do
  ev=$(write_ev "budget-$mode" "$T/repoA/f.txt")
  GIT_DELAY_MODE="$mode" timed_run "$ev"
  check "repository deadline ($mode, ${elapsed}ms): silent, bounded, no marker" \
    '[ -z "$o" ] && [ "$elapsed" -lt 2600 ] && [ ! -s "$P/.agent/LOGS/.overlap-repos.budget-$mode" ]'
  o=$(write_ev "budget-$mode" "$T/repoA/f.txt" | run | ctx)
  check "repository deadline ($mode): next call retries" '[[ "$o" == *"Repo overlap"* ]]'
done
# A stalled builtin filesystem probe must share the same deadline too.
pwd() {
  if [ "${STALL_PROBE:-0}" = 1 ]; then
    case "$PWD" in *repoA-wt) sleep 4 ;; esac
  fi
  builtin pwd "$@"
}
export -f pwd
ev=$(write_ev fs-budget "$T/repoA/f.txt")
STALL_PROBE=1 timed_run "$ev"
check "foreign filesystem probe is bounded and unmarked (${elapsed}ms)" '[ -z "$o" ] && [ "$elapsed" -lt 2600 ] && [ ! -s "$P/.agent/LOGS/.overlap-repos.fs-budget" ]'
unset -f pwd

o=$(write_ev git-failure "$T/repoA/f.txt" | GIT_DELAY_MODE=fail run)
o=$(write_ev git-failure "$T/repoA/f.txt" | run | ctx)
check 'failed discovery does not cache a directory' '[[ "$o" == *"Repo overlap"* ]]'

# Unrelated commands leave before jq: a jq that records its calls proves it.
cat > "$T/bin/jq-spy" <<EOF
#!/bin/bash
echo call >> "$T/jq.log"
exec "$(command -v jq)" "\$@"
EOF
mkdir -p "$T/spy"; mv "$T/bin/jq-spy" "$T/spy/jq"; chmod +x "$T/spy/jq"
ev=$(bash_ev s9 "npm test")
rm -f "$T/jq.log"
o=$(printf '%s' "$ev" | PATH="$T/spy:$PATH" run)
check 'unrelated command: silent, no jq call, no state written' '[ -z "$o" ] && [ ! -e "$T/jq.log" ] && ! ls "$P/.agent/LOGS"/.overlap-*.s9 >/dev/null 2>&1'
ev=$(bash_ev s9 "git status && ls")
o=$(printf '%s' "$ev" | PATH="$T/spy:$PATH" run)
check 'git command that writes nothing: silent' '[ -z "$o" ]'

ev=$(write_ev input-parse "$T/elsewhere/new.txt")
rm -f "$T/jq.log"
o=$(printf '%s' "$ev" | PATH="$T/spy:$PATH" run)
check 'cold input is parsed with one jq call' '[ -z "$o" ] && [ "$(wc -l < "$T/jq.log" | tr -d " ")" = 1 ]'

# Cache hits in new subdirectories must avoid JSON parsing entirely.
ev=$(write_ev hot "$T/repoA/first.txt")
printf '%s' "$ev" | run >/dev/null
ev=$(jq -nc --arg f "$T/repoA/new/sub/file.txt" --arg c "$P" '{session_id:"hot",cwd:$c,tool_name:"Edit",tool_input:{file_path:$f,old_string:"x",new_string:"y"}}')
rm -f "$T/jq.log"
o=$(printf '%s' "$ev" | PATH="$T/spy:$PATH" run)
check 'cached Edit in a new subdirectory: silent and zero jq calls' '[ -z "$o" ] && [ ! -e "$T/jq.log" ]'
export HOT_EVENT="$ev" HOT_PROJECT="$P" HOT_HOOK="$HOOK"
avg=$(python3 - <<'PYTIME'
import os, subprocess, time
start = time.monotonic()
for _ in range(5):
    subprocess.run(['/bin/bash', os.environ['HOT_HOOK']], input=os.environ['HOT_EVENT'], text=True, cwd=os.environ['HOT_PROJECT'], stdout=subprocess.DEVNULL, check=True)
print((time.monotonic() - start) * 1000 / 5)
PYTIME
)
printf 'cached Edit average (5 calls): %s ms\n' "$avg"
if [ -z "${CI:-}" ]; then
  check 'five cached Edit calls average under 50 ms' 'python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 50 else 1)" "$avg"'
fi

# ------------------------------------------------------------------ PR overlap
cat > "$T/bin/gh" <<'EOF'
#!/bin/bash
echo "$*" >> "$GH_LOG"
if [ "${GH_IGNORE_TERM:-0}" = 1 ]; then
  trap '' TERM
  sleep 4
  exit 1
fi
[ -n "${GH_SLEEP:-}" ] && sleep "$GH_SLEEP"
[ "${GH_FAIL:-0}" = 1 ] && { echo "gh: network down" >&2; exit 1; }
case "$1 $2" in
  "api user") echo "${GH_LOGIN:-me-user}" ;;
  "pr view") printf '%s\n' "$GH_PR_JSON" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" GH_LOG="$T/gh.log"
ago() { jq -rn --argjson s "$1" 'now - $s | floor | todate'; }
pr_json() {  # pr_json KIND AUTHOR SECONDS_AGO
  local t; t=$(ago "$3")
  if [ "$1" = review ]; then
    jq -nc --arg a "$2" --arg t "$t" '{number: 42, url: "https://github.com/acme/widget/pull/42", reviews: [{author: {login: $a}, state: "COMMENTED", submittedAt: $t}], comments: []}'
  else
    jq -nc --arg a "$2" --arg t "$t" '{number: 42, url: "https://github.com/acme/widget/pull/42", reviews: [], comments: [{author: {login: $a}, createdAt: $t}]}'
  fi
}

export GH_PR_JSON; GH_PR_JSON=$(pr_json review me-user 3600)
: > "$GH_LOG"
o=$(bash_ev p1 "gh pr review 42 --comment -b 'looks fine'" | run | ctx)
check 'recent review by this account: nudge' '[[ "$o" == *"PR overlap: your GitHub account (me-user) already submitted a review (COMMENTED) at"* && "$o" == *"#42"* ]]'
check 'the PR number reaches gh pr view' 'grep -qx "pr view 42 --json number,url,reviews,comments" "$GH_LOG"'
o=$(bash_ev p1 "gh pr comment 42 -b again" | run | ctx)
check 'same PR again in this session: silent' '[ -z "$o" ]'
for selector in '42 -R acme/widget' 'https://github.com/acme/widget/pull/42' ''; do
  o=$(bash_ev p1 "gh pr comment $selector -b again" | run | ctx)
  check "resolved PR dedupe across selector: $selector" '[ -z "$o" ]'
done
check 'PR marker uses resolved owner/repo#number once' '[ "$(cat "$P/.agent/LOGS/.overlap-prs.p1")" = "acme/widget#42" ]'

# Both filesystem resolution and gh calls share the repository worker budget.
pwd() { [ "${STALL_PR_PWD:-0}" = 1 ] && sleep 4; builtin pwd "$@"; }
cd() { [ "${STALL_PR_CD:-0}" = 1 ] && sleep 4; builtin cd "$@"; }
export -f pwd cd
ev=$(bash_ev pr-path "gh pr comment 42 -b x")
STALL_PR_PWD=1 timed_run "$ev"
check 'PR directory resolution is bounded and unmarked' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$P/.agent/LOGS/.overlap-prs.pr-path" ]'
STALL_PR_CD=1 timed_run "$ev"
check 'PR cd is bounded and unmarked' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$P/.agent/LOGS/.overlap-prs.pr-path" ]'
unset -f pwd cd
o=$(printf '%s' "$ev" | run | ctx)
check 'PR path timeout retries next time' '[[ "$o" == *"PR overlap"* ]]'
ev=$(bash_ev pr-total "gh pr review 42 --approve")
GH_SLEEP=1.2 timed_run "$ev"
check 'PR calls share a two-second overall budget, with no marker' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$P/.agent/LOGS/.overlap-prs.pr-total" ]'
o=$(printf '%s' "$ev" | run | ctx)
check 'PR overall timeout retries next time' '[[ "$o" == *"PR overlap"* ]]'

GH_PR_JSON=$(pr_json review me-user $((7 * 3600)))
o=$(bash_ev hours08 "gh pr review 42 --approve" | MEGAVIBE_OVERLAP_HOURS=08 run 2>"$T/hours.err" | ctx)
check '08 hours is decimal and emits no arithmetic error' '[[ "$o" == *"PR overlap"* ]] && [ ! -s "$T/hours.err" ]'

GH_PR_JSON=$(pr_json review me-user $((10 * 3600)))
o=$(bash_ev p2 "gh pr review 42 --approve" | run | ctx)
check 'review older than 6 hours: silent' '[ -z "$o" ]'
GH_PR_JSON=$(pr_json review someone-else 600)
o=$(bash_ev p3 "gh pr review 42 --approve" | run | ctx)
check 'recent review by another account: silent' '[ -z "$o" ]'
GH_PR_JSON=$(pr_json comment me-user 600)
o=$(bash_ev p4 "gh pr comment https://github.com/acme/widget/pull/42 --body-file /dev/null" | run | ctx)
check 'recent comment by this account: nudge' '[[ "$o" == *"already commented at"* ]]'

GH_PR_JSON=$(pr_json review me-user 600)
o=$(bash_ev p5 "gh pr review 42 --approve" | GH_FAIL=1 run | ctx)
check 'gh failure: silent' '[ -z "$o" ]'
GH_PR_JSON='not json'
o=$(bash_ev p6 "gh pr review 42 --approve" | run | ctx)
check 'unparsable gh output: silent' '[ -z "$o" ]'
GH_PR_JSON=$(pr_json review me-user 600)
start=$(date +%s)
o=$(bash_ev p7 "gh pr review 42 --approve" | GH_SLEEP=8 MEGAVIBE_OVERLAP_GH_TIMEOUT=1 run | ctx)
el=$(( $(date +%s) - start ))
check "hung gh is cut by the timeout: silent and quick (${el}s)" '[ -z "$o" ] && [ "$el" -lt 6 ]'

: > "$GH_LOG"
o=$(bash_ev p8 "gh pr review --request-changes -b 'see notes' -R acme/widget" | run | ctx)
check 'no selector: the branch PR is looked up, with the repo flag' '[[ "$o" == *"PR overlap"* ]] && grep -qx "pr view -R acme/widget --json number,url,reviews,comments" "$GH_LOG"'
: > "$GH_LOG"
o=$(bash_ev p9 "gh api -X POST repos/acme/widget/pulls/42/reviews -f event=COMMENT -f body=ok" | run | ctx)
check 'gh api write to pulls/N/reviews: nudge' '[[ "$o" == *"PR overlap"* ]] && grep -qx "pr view 42 -R acme/widget --json number,url,reviews,comments" "$GH_LOG"'
o=$(bash_ev p10 "gh api repos/acme/widget/issues/42/comments -f body=hello" | run | ctx)
check 'gh api field (implicit POST) to issues/N/comments: nudge' '[[ "$o" == *"PR overlap"* ]]'
: > "$GH_LOG"
o=$(bash_ev p11 "gh api repos/acme/widget/pulls/42/reviews" | run | ctx)
check 'gh api read: silent, gh not called' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
# C8: a failed lookup must not mark the PR as checked.
o=$(bash_ev c8 "gh pr review 42 --approve" | GH_FAIL=1 run | ctx)
o=$(bash_ev c8 "gh pr review 42 --approve" | run | ctx)
check 'C8: after a failed gh call the next call still checks' '[[ "$o" == *"PR overlap"* ]]'
rm -f "$P/.agent/LOGS/.overlap-ghlogin.c8b"
o=$(bash_ev c8b "gh pr review 42 --approve" | GH_SLEEP=8 MEGAVIBE_OVERLAP_GH_TIMEOUT=1 run | ctx)
o=$(bash_ev c8b "gh pr review 42 --approve" | run | ctx)
check 'C8: after a timeout the next call still checks' '[[ "$o" == *"PR overlap"* ]]'
# Flags before the selector.
: > "$GH_LOG"
o=$(bash_ev fo "gh pr review --approve 12" | run | ctx)
check 'flag before the number: PR 12 is looked up' 'grep -qx "pr view 12 --json number,url,reviews,comments" "$GH_LOG"'
: > "$GH_LOG"
o=$(bash_ev fo2 "gh pr comment -R acme/widget --body-file notes.md 7" | run | ctx)
check 'value flags are skipped: PR 7 is looked up' 'grep -qx "pr view 7 -R acme/widget --json number,url,reviews,comments" "$GH_LOG"'

: > "$GH_LOG"
o=$(bash_ev quoted "printf '%s' 'please use gh pr comment 77'" | run)
check 'quoted mention does not invoke gh' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
: > "$GH_LOG"
o=$(bash_ev ampersand "gh pr comment 77 --body 'A & B'" | run)
check 'quoted ampersand preserves PR 77' 'grep -qx "pr view 77 --json number,url,reviews,comments" "$GH_LOG"'
ev=$(bash_ev hardkill "gh pr comment 77 --body ok")
GH_IGNORE_TERM=1 MEGAVIBE_OVERLAP_GH_TIMEOUT=1 timed_run "$ev"
check "SIGTERM-resistant gh is hard bounded and unmarked (${elapsed}ms)" '[ -z "$o" ] && [ "$elapsed" -lt 2500 ] && [ ! -s "$P/.agent/LOGS/.overlap-prs.hardkill" ]'
o=$(bash_ev hardkill "gh pr comment 77 --body ok" | run | ctx)
check 'hard timeout retries next time' '[[ "$o" == *"PR overlap"* ]]'

o=$(bash_ev p12 "gh pr review 42 --approve" | MEGAVIBE_OVERLAP_CHECK=0 run | ctx)
check 'MEGAVIBE_OVERLAP_CHECK=0: PR check silent' '[ -z "$o" ]'

# Exercise each available timeout backend, including the stock macOS Perl fallback.
sed -n '/^bounded()/,/^}/p' "$HOOK" > "$T/bounded.sh"
cat > "$T/resist.sh" <<'EOF'
trap '' TERM
/bin/sleep 4
EOF
for backend in timeout gtimeout perl; do
  limiter=$(command -v "$backend") || continue
  mkdir -p "$T/limiter-$backend"
  ln -s "$limiter" "$T/limiter-$backend/$backend"
  start=$(now_ms)
  PATH="$T/limiter-$backend" /bin/bash -c 'source "$1"; bounded 1 /bin/bash "$2"' bounded-test "$T/bounded.sh" "$T/resist.sh" >/dev/null 2>&1
  rc=$?
  elapsed=$(( $(now_ms) - start ))
  check "$backend kills a TERM-resistant process tree" '[ "$rc" -ne 0 ] && [ "$elapsed" -lt 2500 ]'
done

check 'hook registered for Bash and for Write|Edit|MultiEdit' \
  'jq -e "[.hooks.PreToolUse[] | select(.matcher == \"Bash\" or .matcher == \"Write|Edit|MultiEdit\") | [.hooks[].command] | index(\".claude/hooks/overlap-check.sh\") != null] == [true, true]" "$REPO/template/.claude/settings.json" >/dev/null'
check 'init.sh installs the hook' 'grep -Eq "^for hook in .* overlap-check\.sh( |;)" "$REPO/init.sh"'
check 'hook never denies' '! grep -q "permissionDecision" "$HOOK"'

check 'no hook errors logged' '[ ! -s "$HOME/.megavibe/hook-errors.log" ]'

printf 'overlap-check: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
