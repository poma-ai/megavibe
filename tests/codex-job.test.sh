#!/bin/bash
# /bin/bash tests/codex-job.test.sh
# codex-job.sh against a stub codex:
#  - argument checks: required model and effort, --why for high and --force, nothing above high,
#    a dangling flag exits instead of looping;
#  - the prompt goes on stdin (a leading dash stays text) with the no-terminal-typing rule appended;
#  - the allow-list environment: a caller secret does not reach the job, --inherit-env passes it;
#  - the ledger is valid JSON, even with a tab in --why;
#  - the exit code is passed through; --out and --log resolve against the caller's directory;
#  - the parallel cap holds under simultaneous starts, and stale or reused slots are ignored;
#  - SIGTERM to the wrapper stops the job and records the end.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/codex-job.XXXXXX") || exit 2
trap 'rm -r "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
S="$REPO/scripts/codex-job.sh"
export MEGAVIBE_CODEX_JOBS_DIR="$T/state"
mkdir -p "$T/bin" "$T/work"
cat > "$T/bin/codex" <<'EOF'
#!/bin/bash
d="${STUB_DIR:?}"
printf '%s\n' "$@" > "$d/args.$$"
cat > "$d/stdin.$$"
printf '%s\n' "${CALLER_SECRET-<unset>}" > "$d/env.$$"
ln -sf "args.$$" "$d/args"; ln -sf "stdin.$$" "$d/stdin"; ln -sf "env.$$" "$d/env"; echo $$ > "$d/stubpid"
sleep "${STUB_SLEEP:-0}"
exit "${STUB_RC:-0}"
EOF
chmod +x "$T/bin/codex"
export PATH="$T/bin:$PATH" STUB_DIR="$T" CALLER_SECRET=hunter2
export MEGAVIBE_REVIEWER_ENV_PASS="STUB_DIR STUB_RC STUB_SLEEP"
run() { "$S" "$@" 2>/dev/null; }

run --effort medium --prompt x; [ $? -eq 2 ] && ok || bad "missing --model exits 2"
run --model m --prompt x; [ $? -eq 2 ] && ok || bad "missing --effort exits 2"
o=$("$S" --model m --effort high --prompt x 2>&1); [ $? -eq 2 ] && [[ "$o" == *"--why"* ]] && ok || bad "high without --why refused: $o"
run --model m --effort xhigh --why y --prompt x; [ $? -eq 2 ] && ok || bad "xhigh refused"
run --model m --effort medium; [ $? -eq 2 ] && ok || bad "missing prompt exits 2"
run --model m --effort medium --prompt x --bogus; [ $? -eq 2 ] && ok || bad "unknown flag exits 2"
run --model m --effort low --prompt x --force; [ $? -eq 2 ] && ok || bad "--force without --why refused"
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
ls "$T/state"/*.slot "$T/state"/prompt.* >/dev/null 2>&1 && bad "slot or prompt file left behind" || ok

# --inherit-env passes the caller environment; --why with a tab stays valid JSON
STUB_RC=0 run --model m --effort high --why "$(printf 'prod\t"infra" code')" --prompt x --inherit-env
[ "$(cat "$T/env")" = "hunter2" ] && ok || bad "--inherit-env passes the caller environment"
jq -e . "$T/state/jobs.jsonl" >/dev/null 2>&1 && jq -r 'select(.why!=null and .why!="").why' "$T/state/jobs.jsonl" | grep -q 'prod	"infra" code' && ok || bad "why with tab and quotes recorded as valid JSON"

# the cap: stale and reused slots are ignored, six simultaneous starts with cap 1 admit one
echo "999999 Mon Jan  1 00:00:00 2001" > "$T/state/999999.slot"
echo "$$ Mon Jan  1 00:00:00 2001" > "$T/state/$$.slot"
for n in 1 2 3 4 5 6; do ( STUB_SLEEP=2 "$S" --model m --effort low --prompt "p$n" --max-parallel 1 >/dev/null 2>&1; echo $? > "$T/rc.$n" ) & done
wait
ran=0; refused=0
for n in 1 2 3 4 5 6; do case "$(cat "$T/rc.$n")" in 0) ran=$((ran+1));; 3) refused=$((refused+1));; esac; done
[ "$ran" -eq 1 ] && [ "$refused" -eq 5 ] && ok || bad "cap 1 under six simultaneous starts: ran=$ran refused=$refused"
[ -e "$T/state/999999.slot" ] || [ -e "$T/state/$$.slot" ] && bad "stale or reused slot not cleaned" || ok
STUB_SLEEP=0 run --model m --effort low --prompt d --force --why test; [ $? -eq 0 ] && ok || bad "--force with --why runs"

# SIGTERM stops the job and records the end
STUB_SLEEP=30 "$S" --model m --effort low --prompt sig 2>/dev/null & w=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(ls "$T/state"/*.slot 2>/dev/null)" ] && break; sleep 0.3; done
sleep 0.5
sp=$(cat "$T/stubpid")
kill -TERM "$w"; wait "$w"; rc=$?
[ "$rc" -eq 143 ] && ok || bad "SIGTERM exit 143: $rc"
if [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null; then bad "job left running after SIGTERM"; kill "$sp"; else ok; fi

# ps unusable: the cap still holds (falls back to live pids, never to no cap)
mkdir -p "$T/nops"; printf '#!/bin/sh\nexit 1\n' > "$T/nops/ps"; chmod +x "$T/nops/ps"
for n in 1 2 3; do ( PATH="$T/nops:$PATH" STUB_SLEEP=2 "$S" --model m --effort low --prompt "q$n" --max-parallel 1 >/dev/null 2>&1; echo $? > "$T/rcq.$n" ) & done
wait
ran=0; for n in 1 2 3; do [ "$(cat "$T/rcq.$n")" = 0 ] && ran=$((ran+1)); done
[ "$ran" -eq 1 ] && ok || bad "cap holds without ps: ran=$ran"

# a stale lock left by a dead process is recovered
mkdir "$T/state/.lock"; echo 999999 > "$T/state/.lock/pid"
STUB_SLEEP=0 run --model m --effort low --prompt stale; [ $? -eq 0 ] && ok || bad "stale lock recovered"
[ -e "$T/state/.lock" ] && bad "lock left after run" || ok
[ "$(jq -s 'map(select(.rc==143))|length' "$T/state/jobs.jsonl")" -eq 1 ] && ok || bad "end line for the signalled job"

o=$("$S" --model m --effort medium --prompt x --dry-run 2>/dev/null); [[ "$o" == *"would run:"*"codex exec"* ]] && ok || bad "dry run: $o"

echo "codex-job: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
