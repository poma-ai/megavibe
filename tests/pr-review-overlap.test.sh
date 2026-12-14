#!/bin/bash
# /bin/bash tests/pr-review-overlap.test.sh — pr-review-overlap.sh: this account's recent reviews or comments
# on a pull request before a session posts another. Fixtures only: scratch HOME, a stub gh on PATH.
# Nothing touches the network.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
HOOK="$REPO/template/.claude/hooks/pr-review-overlap.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/pr-review-overlap.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; [ -n "${o:-}" ] && printf '  output: %s\n' "$o"; fi; }

export HOME="$T/home"
unset MEGAVIBE_OVERLAP_CHECK MEGAVIBE_OVERLAP_HOURS MEGAVIBE_OVERLAP_GH_TIMEOUT
mkdir -p "$HOME/.megavibe" "$T/bin"
P="$T/proj"; mkdir -p "$P/.agent/LOGS"   # the session's own megavibe project
S="$P/.agent/LOGS"
bash_ev() { jq -nc --arg s "$1" --arg cmd "$2" --arg c "$P" '{session_id: $s, cwd: $c, tool_name: "Bash", tool_input: {command: $cmd}}'; }
run() { (cd "${RUN_DIR:-$P}" && /bin/bash "$HOOK"); }   # the shebang's shell (3.2 on macOS)
ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null; }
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
check 'PR marker uses resolved owner/repo#number once' '[ "$(cat "$S/.pr-overlap-prs.p1")" = "acme/widget#42" ]'

# Both filesystem resolution and gh calls share the repository worker budget.
pwd() { [ "${STALL_PR_PWD:-0}" = 1 ] && sleep 4; builtin pwd "$@"; }
cd() { [ "${STALL_PR_CD:-0}" = 1 ] && sleep 4; builtin cd "$@"; }
export -f pwd cd
ev=$(bash_ev pr-path "gh pr comment 42 -b x")
STALL_PR_PWD=1 timed_run "$ev"
check 'PR directory resolution is bounded and unmarked' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$S/.pr-overlap-prs.pr-path" ]'
STALL_PR_CD=1 timed_run "$ev"
check 'PR cd is bounded and unmarked' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$S/.pr-overlap-prs.pr-path" ]'
unset -f pwd cd
o=$(printf '%s' "$ev" | run | ctx)
check 'PR path timeout retries next time' '[[ "$o" == *"PR overlap"* ]]'
ev=$(bash_ev pr-total "gh pr review 42 --approve")
GH_SLEEP=1.2 timed_run "$ev"
check 'PR calls share a two-second overall budget, with no marker' '[ "$elapsed" -lt 2600 ] && [ -z "$o" ] && [ ! -s "$S/.pr-overlap-prs.pr-total" ]'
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
rm -f "$S/.pr-overlap-ghlogin.c8b"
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
check "SIGTERM-resistant gh is hard bounded and unmarked (${elapsed}ms)" '[ -z "$o" ] && [ "$elapsed" -lt 2500 ] && [ ! -s "$S/.pr-overlap-prs.hardkill" ]'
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

# The gh api endpoint alone decides: quoted bodies and later arguments cannot.
: > "$GH_LOG"
o=$(bash_ev api-body "gh api -X POST repos/acme/widget/issues/9/labels -f body='see repos/acme/widget/pulls/42/reviews'" | run | ctx)
check 'gh api: a PR endpoint inside a body does not count' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
o=$(bash_ev api-later "gh api graphql -f query=x repos/acme/widget/pulls/42/reviews" | run | ctx)
check 'gh api: a PR path after the endpoint does not count' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
o=$(bash_ev api-hdr "gh api -H 'X-Note: repos/acme/widget/pulls/42/reviews' -X POST user/keys -f k=v" | run | ctx)
check 'gh api: a PR path in a header value does not count' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
o=$(bash_ev api-get "gh api --method GET repos/acme/widget/pulls/42/comments -f per_page=5" | run | ctx)
check 'gh api: explicit GET with fields is a read' '[ -z "$o" ] && [ ! -s "$GH_LOG" ]'
o=$(bash_ev api-flagfirst "gh api --hostname github.com -H 'Accept: x' --method=POST /repos/acme/widget/pulls/42/comments -f body=x" | run | ctx)
check 'gh api: value flags before the endpoint are skipped' '[[ "$o" == *"PR overlap"* ]] && grep -qx "pr view 42 -R acme/widget --json number,url,reviews,comments" "$GH_LOG"'
: > "$GH_LOG"
o=$(bash_ev api-ph "gh api repos/{owner}/{repo}/pulls/42/reviews --input review.json" | run | ctx)
check 'gh api: {owner}/{repo} placeholders leave the repo to gh' '[[ "$o" == *"PR overlap"* ]] && grep -qx "pr view 42 --json number,url,reviews,comments" "$GH_LOG"'

# Fast exit: without "gh " the hook makes no jq call and writes nothing.
cat > "$T/jq-spy" <<EOF
#!/bin/bash
echo call >> "$T/jq.log"
exec "$(command -v jq)" "\$@"
EOF
mkdir -p "$T/spy"; mv "$T/jq-spy" "$T/spy/jq"; chmod +x "$T/spy/jq"
for cmd in "npm test" "git commit -m x" "git -C /tmp worktree add ../w"; do
  rm -f "$T/jq.log"
  o=$(bash_ev fast "$cmd" | PATH="$T/spy:$PATH" run)
  check "no gh ($cmd): silent, no jq call, no state" '[ -z "$o" ] && [ ! -e "$T/jq.log" ] && ! ls "$S"/.pr-overlap-*.fast >/dev/null 2>&1'
done
ev=$(jq -nc --arg c "$P" '{session_id: "w", cwd: $c, tool_name: "Write", tool_input: {file_path: "/tmp/x", content: "gh pr review 1"}}')
o=$(printf '%s' "$ev" | run)
check 'a Write whose content mentions gh: silent' '[ -z "$o" ]'

check 'hook registered for Bash only' \
  'jq -e "[.hooks.PreToolUse[] | select([.hooks[].command] | index(\".claude/hooks/pr-review-overlap.sh\") != null) | .matcher] == [\"Bash\"]" "$REPO/template/.claude/settings.json" >/dev/null'
check 'init.sh installs the hook' 'grep -Eq "^for hook in .* pr-review-overlap\.sh( |;)" "$REPO/init.sh"'
check 'no trace of the removed repository layer' '! grep -Eq "overlap-check|claude}/sessions|repo-worker|git-common-dir|Write.Edit" "$HOOK" && ! grep -q "overlap-check" "$REPO/template/.claude/settings.json" "$REPO/init.sh"'
check 'hook never denies' '! grep -q "permissionDecision" "$HOOK"'

check 'no hook errors logged' '[ ! -s "$HOME/.megavibe/hook-errors.log" ]'

printf 'pr-review-overlap: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
