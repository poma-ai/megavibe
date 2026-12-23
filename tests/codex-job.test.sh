#!/bin/bash
# /bin/bash tests/codex-job.test.sh
# codex-job.sh against a stub codex:
#  - argument checks: required model and effort, --why for high, nothing above high, a dangling
#    flag exits instead of looping;
#  - the prompt goes on stdin (a leading dash stays text) with the no-terminal-typing rule appended;
#  - the allow-list environment: a caller secret does not reach the job, --inherit-env passes it;
#  - the ledger is valid JSON, even with a tab in --why;
#  - the exit code is passed through; --out and --log resolve against the caller's directory;
#  - SIGTERM to the wrapper stops the job's whole process group and records the end;
#  - a state directory that cannot be created exits 4 before the job starts.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/codex-job.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
# The usage router that runs before a job must not see or write the caller's own files.
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CODEX_HOME="$T/home/.codex" CLAUDE_CONFIG_DIR="$T/home/.claude"
unset MEGAVIBE_CODEX_HOME; mkdir -p "$MEGAVIBE_HOME" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR"
trap 'rm -r "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
S="$REPO/scripts/codex-job.sh"
export MEGAVIBE_CODEX_JOBS_DIR="$T/state"
mkdir -p "$T/bin" "$T/work"
# stub codex: records argv, stdin and one env var; optionally starts a grandchild; sleeps; exits
cat > "$T/bin/codex" <<'EOF'
#!/bin/bash
d="${STUB_DIR:?}"
printf '%s\n' "$@" > "$d/args.$$"
cat > "$d/stdin.$$"
printf '%s\n' "${CALLER_SECRET-<unset>}" > "$d/env.$$"
printf '%s|%s\n' "${CLAUDE_CODE_OAUTH_TOKEN-<unset>}" "${MEGAVIBE_OAUTH_TOKEN_SOURCE-<unset>}" > "$d/oauth"
ln -sf "args.$$" "$d/args"; ln -sf "stdin.$$" "$d/stdin"; ln -sf "env.$$" "$d/env"; echo $$ > "$d/stubpid"
if [ -n "${STUB_CHILD:-}" ]; then sleep 60 & echo $! > "$d/childpid"; fi
sleep "${STUB_SLEEP:-0}"
exit "${STUB_RC:-0}"
EOF
chmod +x "$T/bin/codex"
export PATH="$T/bin:$PATH" STUB_DIR="$T" CALLER_SECRET=hunter2
export MEGAVIBE_REVIEWER_ENV_PASS="STUB_DIR STUB_RC STUB_SLEEP STUB_CHILD"
run() { "$S" "$@" 2>/dev/null; }

run --effort medium --prompt x; [ $? -eq 2 ] && ok || bad "missing --model exits 2"
run --model m --prompt x; [ $? -eq 2 ] && ok || bad "missing --effort exits 2"
o=$("$S" --model m --effort high --prompt x 2>&1); [ $? -eq 2 ] && [[ "$o" == *"--why"* ]] && ok || bad "high without --why refused: $o"
run --model m --effort xhigh --why y --prompt x; [ $? -eq 2 ] && ok || bad "xhigh refused"
run --model m --effort medium; [ $? -eq 2 ] && ok || bad "missing prompt exits 2"
run --model m --effort medium --prompt x --bogus; [ $? -eq 2 ] && ok || bad "unknown flag exits 2"
( "$S" --model m --effort medium --prompt x --model 2>/dev/null ) & p=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$p" 2>/dev/null || break; sleep 0.3; done
if kill -0 "$p" 2>/dev/null; then kill "$p"; bad "dangling --model loops"; else wait "$p"; [ $? -eq 2 ] && ok || bad "dangling --model exits 2"; fi

# a normal run, from another directory with relative --out/--log
( cd "$T/work" && echo "caller stdin" | STUB_RC=5 "$S" --model small-m --effort low --prompt "-h do the thing" --cwd "$T" --out out.md --log run.log 2>/dev/null ); rc=$?
[ "$rc" -eq 5 ] && ok || bad "rc passed through: $rc"
grep -qx -- "small-m" "$T/args" && grep -qx -- "model_reasoning_effort=low" "$T/args" && ok || bad "model and effort passed: $(tr '\n' ' ' < "$T/args")"
[ "$(tail -1 "$T/args")" = "-" ] && ok || bad "prompt read from stdin (last arg -): $(tail -1 "$T/args")"
grep -q -- "-h do the thing" "$T/args" && bad "prompt leaked into argv" || ok
grep -q -- "-h do the thing" "$T/stdin" && grep -q "never type into a terminal multiplexer pane" "$T/stdin" && ok || bad "prompt and rule on stdin"
grep -q "caller stdin" "$T/stdin" && bad "caller stdin reached the job" || ok
grep -qx -- "$T/work/out.md" "$T/args" && ok || bad "--out resolved against the caller's directory"
[ -f "$T/work/run.log" ] && ok || bad "--log resolved against the caller's directory"
grep -qx -- "workspace-write" "$T/args" && grep -qx -- "allow_login_shell=false" "$T/args" && ok || bad "default sandbox and worker policy"
[ "$(cat "$T/env")" = "<unset>" ] && ok || bad "caller secret reached the job: $(cat "$T/env")"
jq -e . "$T/state/jobs.jsonl" >/dev/null 2>&1 && [ "$(jq -s 'map(select(.rc==5))|length' "$T/state/jobs.jsonl")" -eq 1 ] && ok || bad "ledger valid with an end line"
ls "$T/state"/prompt.* >/dev/null 2>&1 && bad "prompt file left behind" || ok

# --inherit-env passes the caller environment; --why with a tab stays valid JSON
STUB_RC=0 run --model m --effort high --why "$(printf 'prod\t"infra" code')" --prompt x --inherit-env
[ "$(cat "$T/env")" = "hunter2" ] && ok || bad "--inherit-env passes the caller environment"
jq -e . "$T/state/jobs.jsonl" >/dev/null 2>&1 && jq -r 'select(.why!=null and .why!="").why' "$T/state/jobs.jsonl" | grep -q 'prod	"infra" code' && ok || bad "why with tab and quotes recorded as valid JSON"

# the launcher's stored fallback token is not the caller's own and never reaches the job; a token the user set does
STUB_RC=0 CLAUDE_CODE_OAUTH_TOKEN=dummy-stored MEGAVIBE_OAUTH_TOKEN_SOURCE=fallback run --model m --effort low --prompt x --inherit-env
[ "$(cat "$T/oauth")" = "<unset>|<unset>" ] && [ "$(cat "$T/env")" = "hunter2" ] && ok || bad "--inherit-env passed the launcher's fallback token: $(cat "$T/oauth")"
STUB_RC=0 CLAUDE_CODE_OAUTH_TOKEN=dummy-own run --model m --effort low --prompt x --inherit-env
[ "$(cat "$T/oauth")" = "dummy-own|<unset>" ] && ok || bad "--inherit-env keeps the caller's own token: $(cat "$T/oauth")"

# SIGTERM stops the whole process group (codex and a command it started) and records the end
rm -f "$T/stubpid" "$T/childpid"
STUB_SLEEP=30 STUB_CHILD=1 "$S" --model m --effort low --prompt sig 2>/dev/null & w=$!
for _ in $(seq 1 30); do [ -s "$T/childpid" ] && break; sleep 0.2; done
sp=$(cat "$T/stubpid" 2>/dev/null); cp=$(cat "$T/childpid" 2>/dev/null)
kill -TERM "$w"; wait "$w"; rc=$?
[ "$rc" -eq 143 ] && ok || bad "SIGTERM exit 143: $rc"
sleep 0.5
if [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null; then bad "codex left running after SIGTERM"; kill "$sp"; else ok; fi
if [ -n "$cp" ] && kill -0 "$cp" 2>/dev/null; then bad "grandchild left running after SIGTERM"; kill "$cp"; else ok; fi
[ "$(jq -s 'map(select(.rc==143))|length' "$T/state/jobs.jsonl")" -eq 1 ] && ok || bad "end line for the signalled job"

# a state directory that cannot be created: exit 4, the job never starts
rm -f "$T/stubpid"; printf 'x' > "$T/notadir"
MEGAVIBE_CODEX_JOBS_DIR="$T/notadir/state" run --model m --effort low --prompt x; rc=$?
[ "$rc" -eq 4 ] && [ ! -e "$T/stubpid" ] && ok || bad "unwritable state dir exits 4 without starting: rc=$rc"

o=$("$S" --model m --effort medium --prompt x --dry-run 2>/dev/null); [[ "$o" == *"would run:"*"codex exec"* ]] && ok || bad "dry run: $o"

echo "codex-job: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
