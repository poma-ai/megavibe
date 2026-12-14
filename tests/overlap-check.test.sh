#!/bin/bash
# /bin/bash tests/overlap-check.test.sh — overlap-check.sh: other live sessions in the same repository,
# and this account's recent posts on a pull request. Fixtures only: scratch HOME, a scratch Claude session
# registry (CLAUDE_CONFIG_DIR), throwaway git repos, `sleep` processes as live sessions, a stub gh on PATH.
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
git config --global user.email "dev@example.test"; git config --global user.name dev   # EXAMPLE: fixture
git config --global init.defaultBranch main
mkrepo() { git init -q "$1" && git -C "$1" commit -q --allow-empty -m init; }
mkrepo "$T/repoA"; mkrepo "$T/repoB"; mkrepo "$T/repoC"
git -C "$T/repoA" worktree add -q -b topic "$T/repoA-wt" 2>/dev/null
P="$T/proj"; mkdir -p "$P/.agent/LOGS"   # the session's own megavibe project

live() { sleep 600 & PIDS+=("$!"); LAST=$!; }
register() {  # register PID SESSION CWD NAME [PROCSTART]
  jq -nc --argjson pid "$1" --arg sid "$2" --arg cwd "$3" --arg name "$4" --arg ps "${5:-}" \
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
# C20: UTF-8 names survive; control characters do not.
live; U=$LAST; register "$U" other-u "$T/repoA" "$(printf 'J\303\274rgen \342\200\224 tab\001')"
o=$(write_ev c20 "$T/repoA/u.txt" | run | ctx)
check 'C20: UTF-8 name kept, control character dropped' '[[ "$o" == *"pid $U \"Jürgen  tab\""* ]]'

o=$(write_ev s7 "$T/repoA/f.txt" | MEGAVIBE_OVERLAP_CHECK=0 run | ctx)
check 'MEGAVIBE_OVERLAP_CHECK=0: silent' '[ -z "$o" ]'
mkdir -p "$T/noagent"
o=$(write_ev s8 "$T/repoA/f.txt" | RUN_DIR="$T/noagent" run | ctx)
check 'outside a megavibe project: silent' '[ -z "$o" ]'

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

# ------------------------------------------------------------------ PR overlap
cat > "$T/bin/gh" <<'EOF'
#!/bin/bash
echo "$*" >> "$GH_LOG"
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

o=$(bash_ev p12 "gh pr review 42 --approve" | MEGAVIBE_OVERLAP_CHECK=0 run | ctx)
check 'MEGAVIBE_OVERLAP_CHECK=0: PR check silent' '[ -z "$o" ]'

check 'hook registered for Bash and for Write|Edit|MultiEdit' \
  'jq -e "[.hooks.PreToolUse[] | select(.matcher == \"Bash\" or .matcher == \"Write|Edit|MultiEdit\") | [.hooks[].command] | index(\".claude/hooks/overlap-check.sh\") != null] == [true, true]" "$REPO/template/.claude/settings.json" >/dev/null'
check 'init.sh installs the hook' 'grep -Eq "^for hook in .* overlap-check\.sh( |;)" "$REPO/init.sh"'
check 'hook never denies' '! grep -q "permissionDecision" "$HOOK"'

check 'no hook errors logged' '[ ! -s "$HOME/.megavibe/hook-errors.log" ]'

printf 'overlap-check: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
