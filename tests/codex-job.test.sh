#!/bin/bash
# /bin/bash tests/codex-job.test.sh
# codex-job.sh: required model/effort, --why for high, refusal above high, parallel cap with
# stale pid cleanup, stdin closed, the no-terminal-typing rule appended, ledger lines, rc passed.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/codex-job.XXXXXX") || exit 2
trap 'rm -r "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
S="$REPO/scripts/codex-job.sh"
export MEGAVIBE_CODEX_JOBS_DIR="$T/state"
mkdir -p "$T/bin"
# stub codex: records argv and whether stdin is empty, exits with $STUB_RC after $STUB_SLEEP
cat > "$T/bin/codex" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$STUB_ARGS"
if read -t 1 -r line; then echo "stdin-had-data" >> "$STUB_ARGS"; else echo "stdin-empty" >> "$STUB_ARGS"; fi
sleep "${STUB_SLEEP:-0}"
exit "${STUB_RC:-0}"
EOF
chmod +x "$T/bin/codex"
export PATH="$T/bin:$PATH" STUB_ARGS="$T/args"

"$S" --effort medium --prompt x >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "missing --model exits 2"
"$S" --model m --prompt x >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "missing --effort exits 2"
o=$("$S" --model m --effort high --prompt x 2>&1); [ $? -eq 2 ] && [[ "$o" == *"--why"* ]] && ok || bad "high without --why refused: $o"
"$S" --model m --effort xhigh --why y --prompt x >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "xhigh refused"
"$S" --model m --effort medium >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "missing prompt exits 2"
"$S" --model m --effort medium --prompt x --bogus >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "unknown flag exits 2"

# a normal run: args, closed stdin, appended rule, rc passed through, ledger written
echo "hello from stdin" | STUB_RC=5 "$S" --model small-m --effort low --prompt "do the thing" --cwd "$T" --out "$T/out.md" 2>/dev/null; rc=$?
[ "$rc" -eq 5 ] && ok || bad "rc passed through: $rc"
grep -qx -- "small-m" "$T/args" && grep -qx -- "model_reasoning_effort=low" "$T/args" && ok || bad "model and effort passed: $(tr '\n' ' ' < "$T/args")"
grep -qx "stdin-empty" "$T/args" && ok || bad "stdin closed"
grep -q "never type into a terminal multiplexer pane" "$T/args" && grep -q "do the thing" "$T/args" && ok || bad "rule appended to prompt"
grep -qx -- "-o" "$T/args" && grep -qx -- "$T/out.md" "$T/args" && ok || bad "--out maps to -o"
grep -qx -- "workspace-write" "$T/args" && ok || bad "default sandbox workspace-write"
[ "$(grep -c '"start"' "$T/state/jobs.jsonl")" -eq 1 ] && grep -q '"rc":5' "$T/state/jobs.jsonl" && ok || bad "ledger start and end"
ls "$T/state"/*.pid >/dev/null 2>&1 && bad "pid file left behind" || ok

# --why lands in the ledger, quotes escaped
STUB_RC=0 "$S" --model m --effort high --why 'production "infra" code' --prompt x 2>/dev/null
grep -q 'production \\"infra\\" code' "$T/state/jobs.jsonl" && ok || bad "why recorded and escaped"

# parallel cap: two live jobs, the third refused; --force passes; stale pid files ignored
echo 999999 > "$T/state/999999.pid"
STUB_SLEEP=3 "$S" --model m --effort low --prompt a 2>/dev/null & j1=$!
STUB_SLEEP=3 "$S" --model m --effort low --prompt b 2>/dev/null & j2=$!
sleep 1
o=$("$S" --model m --effort low --prompt c 2>&1); rc=$?
[ "$rc" -eq 3 ] && [[ "$o" == *"cap 2"* ]] && ok || bad "third job refused at cap 2: rc=$rc $o"
[ -e "$T/state/999999.pid" ] && bad "stale pid file not cleaned" || ok
STUB_SLEEP=0 "$S" --model m --effort low --prompt d --force 2>/dev/null; [ $? -eq 0 ] && ok || bad "--force passes the cap"
MEGAVIBE_CODEX_JOBS_MAX=5 STUB_SLEEP=0 "$S" --model m --effort low --prompt e 2>/dev/null; [ $? -eq 0 ] && ok || bad "env raises the cap"
wait "$j1" "$j2"

# dry run prints the command and starts nothing
o=$("$S" --model m --effort medium --prompt x --dry-run 2>/dev/null); [[ "$o" == *"would run:"*"codex exec"* ]] && ok || bad "dry run: $o"

echo "codex-job: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
