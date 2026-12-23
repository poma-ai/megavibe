#!/bin/bash
# /bin/bash tests/oauth-token-fallback.test.sh
# The stored long-lived token is offered only when the login is about to lapse, never when it is
# healthy, unknown, or the environment already carries one; it is never printed except on stdout
# for the launcher, and the notice on stderr never contains it.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/oauth-fb.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
# Nothing below may reach the machine's Keychain or a real claude, whatever fails: stubs that answer
# nothing come first on every PATH, and the scratch TMPDIR goes through every `env -i`.
export TMPDIR="$T/tmp"; SAFE="$T/safebin"; mkdir -p "$TMPDIR" "$SAFE"
printf '#!/bin/sh\nexit 44\n' > "$SAFE/security"; printf '#!/bin/sh\nexit 97\n' > "$SAFE/claude"
chmod +x "$SAFE/security" "$SAFE/claude"; export PATH="$SAFE:$PATH"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
NOW=1793541600
TOKEN="sk-ant-oat01-EXAMPLE-token-that-must-never-reach-stderr-0000"   # EXAMPLE: the leak scanner's placeholder convention
status() {   # status FILE HOURS_LEFT [loggedIn] [method]
  local iso
  iso=$(awk -v n="$NOW" -v h="$2" 'BEGIN { printf "%d", n + h * 3600 }')
  iso=$(date -u -r "$iso" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d "@$iso" +%Y-%m-%dT%H:%M:%S.000Z)
  printf '{"loggedIn":%s,"authMethod":"%s","loginExpiresAt":"%s"}\n' "${3:-true}" "${4:-claude.ai}" "$iso" > "$1"
}
RC=0; out=""; err=""
run() {   # run STATUS_FILE [env assignments...]: sets out, err, RC
  local st="$1"; shift
  out=$(env -i TMPDIR="$TMPDIR" PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$st" "$@" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
  err=$(cat "$T/err")
}
printf '%s\n' "$TOKEN" > "$T/tok"

status "$T/soon.json" 10
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "login expires in 10 h: token offered" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'
check "stderr names the source, never the token" '[[ "$err" == *"stored long-lived token (file)"* ]] && [[ "$err" != *"$TOKEN"* ]]'

status "$T/healthy.json" 400
run "$T/healthy.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "healthy login: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ] && [ -z "$err" ]'

status "$T/edge.json" 60
run "$T/edge.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "60 h left, default horizon 24 h: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'
run "$T/edge.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS=72
check "60 h left, horizon 72 h: offered" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

status "$T/gone.json" -3
run "$T/gone.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "login already expired: offered" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

printf '{"loggedIn":true,"authMethod":"claude.ai"}\n' > "$T/unknown.json"
run "$T/unknown.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "lifetime unknown: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'

run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" CLAUDE_CODE_OAUTH_TOKEN=explicit
check "an explicit environment value wins: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" MEGAVIBE_OAUTH_TOKEN_FALLBACK=0
check "switched off: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/missing"
check "no stored token: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'

status "$T/thirty.json" 30
run "$T/thirty.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "30 h left, default horizon 24 h: nothing offered (the default is pinned)" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'sk-ant-\n' > "$T/bare"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/bare"
check "the bare prefix is not a token" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'sk-ant-api03-%s\n' "$(head -c 60 /dev/zero | tr '\0' 'a')" > "$T/apikey"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/apikey"
check "an API-key-shaped value is not a token" '[ "$RC" = 1 ] && [ -z "$out" ]'
# A healthy login whose status call fails, with only a stale stored record to read: no fallback.
STALE=$(( (NOW - 40 * 3600) * 1000 ))   # a record that reads as expired 40 h ago (exit 1 from the checker on its own)
printf '{"claudeAiOauth":{"accessToken":"x","refreshToken":"y","expiresAt":%s,"refreshTokenExpiresAt":%s}}\n' "$STALE" "$STALE" > "$T/stale-creds.json"
o2=$(env -i TMPDIR="$TMPDIR" PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_CREDENTIALS="$T/stale-creds.json" bash "$REPO/scripts/claude-auth-check.sh" 24 --quiet 2>&1); rc2=$?
check "the stale record reads as expired to the checker (exit 1, no status marker)" '[ "$rc2" = 1 ] && [[ "$o2" != *"(claude auth status)"* ]]'
out=$(env -i TMPDIR="$TMPDIR" PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_CREDENTIALS="$T/stale-creds.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "a stale stored record alone never triggers the fallback" '[ "$RC" = 1 ] && [ -z "$out" ]'
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" SHELLOPTS=errexit
check "an exported errexit does not stop the fallback" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'
printf '%s\nsecond-line\n' "$TOKEN" > "$T/twolines"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/twolines"
check "a token file with a second line is refused" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'not-a-token\n' > "$T/bad"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/bad"
check "a value that is not a token is ignored" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'sk-ant-has space\n' > "$T/space"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/space"
check "a value with whitespace is ignored" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'b64:%s\n' "$(printf '%s' "$TOKEN" | base64 | tr -d '\n')" > "$T/b64"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/b64"
check "a b64: value is decoded" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

printf '%s\r\n' "$TOKEN" > "$T/crlf"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/crlf"
check "a CRLF line is normalized" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'
printf 'sk-ant-%s\n' "$(head -c 600 /dev/zero | tr '\0' 'a')" > "$T/big"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/big"
check "an oversized value is ignored" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'sk-ant-bad;chars\n' > "$T/chars"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/chars"
check "characters outside the token alphabet are ignored" '[ "$RC" = 1 ] && [ -z "$out" ]'
printf 'b64:!!!not-base64!!!\n' > "$T/badb64"
run "$T/soon.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/badb64"
check "undecodable b64 is ignored" '[ "$RC" = 1 ] && [ -z "$out" ]'

# Keychain path: a fake `security` on PATH that answers only for one service.
FB="$T/fakebin"; mkdir -p "$FB"
printf '#!/bin/sh\n[ "$1 $2 $3" = "find-generic-password -s megavibe:CLAUDE_CODE_OAUTH_TOKEN" ] && { printf "%%s\\n" "%s"; exit 0; }\nexit 44\n' "$TOKEN" > "$FB/security"
chmod +x "$FB/security"
out=$(env -i TMPDIR="$TMPDIR" PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: found under the default service" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ] && grep -q "(keychain)" "$T/err"'

printf '#!/bin/sh\ncase "$3" in megavibe:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "not-a-token"; exit 0;; other:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "%s"; exit 0;; esac\nexit 44\n' "$TOKEN" > "$FB/security"
out=$(env -i TMPDIR="$TMPDIR" PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_OAUTH_TOKEN_KEYCHAIN="megavibe:CLAUDE_CODE_OAUTH_TOKEN other:CLAUDE_CODE_OAUTH_TOKEN" MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: an invalid first service is skipped, the second is used" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

# Keychain item age: a fake `security` that answers both the value and the attributes.
mkfake() {   # mkfake MDAT: security prints the token for -w, else an attribute block carrying MDAT
  printf '#!/bin/sh\ncase "$*" in *" -w") printf "%%s\\n" "%s"; exit 0;; esac\nprintf "keychain: \\"x\\"\\n    \\"mdat\\"<timedate>=0x00  \\"%sZ\\\\000\\"\\n"\nexit 0\n' "$TOKEN" "$1" > "$FB/security"
}
mkfake 20261217110000
out=$(env -i TMPDIR="$TMPDIR" PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "a fresh Keychain item is offered" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'
mkfake 20250101000000
out=$(env -i TMPDIR="$TMPDIR" PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "a Keychain item older than 330 days is refused" '[ "$RC" = 1 ] && [ -z "$out" ]'
out=$(env -i TMPDIR="$TMPDIR" PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_OAUTH_TOKEN_MAX_AGE_DAYS=9999 MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "the age limit is configurable" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

# The launcher: launch_claude is extracted and run with a fake claude, so the real wiring is exercised.
FN="$T/launch_claude.sh"; sed -n '/^auth_tmpfile() {/,/^}/p;/^launch_claude() {/,/^}/p' "$REPO/megavibe" > "$FN"
check "launch_claude was extracted" '[ -s "$FN" ]'
FH="$T/home/scripts"; mkdir -p "$FH"
printf '#!/bin/sh\necho "args:$*" > "%s/seen"; echo "tok:${CLAUDE_CODE_OAUTH_TOKEN:+set}" >> "%s/seen"; echo "src:${MEGAVIBE_OAUTH_TOKEN_SOURCE:-}" >> "%s/seen"\n' "$T" "$T" "$T" > "$FB/claude"; chmod +x "$FB/claude"
printf '#!/bin/sh\necho "%s"\n' "$TOKEN" > "$FH/oauth-token-fallback.sh"
launch() {   # launch [env assignments...] -- args: runs the extracted function; the fake claude records what it saw
  local e=(); while [ "$1" != "--" ]; do e+=("$1"); shift; done; shift
  : > "$T/seen"
  env -i TMPDIR="$TMPDIR" PATH="$FB:$SAFE:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/home" MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0 AUTH_JSON='{}' AUTH_LOGGED_IN=true ${e[@]+"${e[@]}"} bash -c 'set -euo pipefail; source "$1"; shift; launch_claude "$@"' _ "$FN" "$@" 2>"$T/lerr"
}
launch -- --dangerously-skip-permissions --remote-control --foo
check "fallback: the token reaches claude, --remote-control is dropped, the rest is kept" 'grep -q "^tok:set" "$T/seen" && grep -q "^src:fallback" "$T/seen" && grep -q "^args:--dangerously-skip-permissions --foo$" "$T/seen"'
check "fallback: one notice, never the token" 'grep -q "Remote Control is off" "$T/lerr" && ! grep -q "$TOKEN" "$T/lerr"'
check "fallback: exactly one notice line" '[ "$(grep -c "Remote Control is off" "$T/lerr")" = 1 ]'
# Under bash -x the token must not appear anywhere on stderr (the launcher's own trace included).
: > "$T/seen"
env -i TMPDIR="$TMPDIR" PATH="$FB:$SAFE:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/home" MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0 AUTH_JSON='{}' AUTH_LOGGED_IN=true bash -x -c 'source "$1"; shift; launch_claude "$@"' _ "$FN" --remote-control 2>"$T/xerr"
check "bash -x: the token still reached claude" 'grep -q "^tok:set" "$T/seen"'
check "bash -x: the token appears nowhere in the trace" '! grep -q "$TOKEN" "$T/xerr" && grep -q "+ launch_claude\|+ source\|+ exec" "$T/xerr"'
launch CLAUDE_CODE_OAUTH_TOKEN=explicit -- --remote-control
check "an explicit token: claude keeps --remote-control and the launcher exports nothing new" 'grep -q "^args:--remote-control$" "$T/seen" && grep -q "^src:$" "$T/seen"'
launch CLAUDE_CODE_OAUTH_TOKEN= -- --remote-control
check "an empty token variable counts as unset" 'grep -q "^tok:set" "$T/seen" && grep -q "^args:$" "$T/seen"'
printf '#!/bin/sh\nexit 1\n' > "$FH/oauth-token-fallback.sh"
launch -- --remote-control --foo
check "no token offered: claude starts untouched" 'grep -q "^tok:$" "$T/seen" && grep -q "^args:--remote-control --foo$" "$T/seen"'
printf '#!/bin/sh\nexit 7\n' > "$FH/oauth-token-fallback.sh"
launch -- --remote-control
check "a failing fallback never stops claude from starting" 'grep -q "^args:--remote-control$" "$T/seen"'
mv "$FH/oauth-token-fallback.sh" "$T/moved-fallback.sh"
launch -- --remote-control
check "a missing fallback script: claude starts untouched" 'grep -q "^args:--remote-control$" "$T/seen"'

# The launcher's login step (before launch_claude), extracted with its helpers and run under the launcher's
# shell options; launch_claude follows it, so one run is a whole launch.
PF="$T/preflight.sh"
sed -n '/^# Check subscription login/,/^# Barred: a launch/p' "$REPO/megavibe" | sed '$d' > "$PF"
check "the preflight block was extracted" '[ -s "$PF" ] && grep -q "claude auth login" "$PF"'
HELPERS="$T/helpers.sh"
for f in run_bounded auth_tmpfile read_auth_status auth_record_file record_auth_method auth_record_allows auth_refuse settings_have_api_key_helper launch_claude; do
  sed -n "/^$f() {/,/^}/p" "$REPO/megavibe"
done > "$HELPERS"
PROJ="$T/proj"; mkdir -p "$PROJ/.claude" "$T/.claude"   # the launch's project and user settings
PH="$T/pfhome/scripts"; mkdir -p "$PH"; cp "$REPO/scripts/oauth-token-fallback.sh" "$REPO/scripts/claude-auth-check.sh" "$PH/"
PB="$T/pfbin"; mkdir -p "$PB"
REC="$T/pfhome/state/auth-method.$(printf "%s" "$T/.claude" | cksum | tr -cd "0-9")"   # one record per config directory
# A stub claude: the body (on stdin) handles `auth status`; $n is the number of this status call.
stub() {
  { printf '#!/bin/sh\nT="%s"\n' "$T"
    printf '%s\n' 'if [ "${1:-} ${2:-}" = "auth login" ]; then echo login >> "$T/login-called"; [ -e "$T/login-ok" ]; exit; fi' \
      'if [ "${1:-} ${2:-}" != "auth status" ]; then { echo "tok:${CLAUDE_CODE_OAUTH_TOKEN:+set}"; echo "args:$*"; } > "$T/seen"; exit 0; fi' \
      'echo call >> "$T/calls"; n=$(($(wc -l < "$T/calls")))'
    cat; } > "$PB/claude"; chmod +x "$PB/claude"
}
STATUS_LOGGED_OUT='{"loggedIn":false,"authMethod":"none"}'
status "$T/sub-ok.json" 400
status "$T/sub-soon.json" 10
status "$T/key.json" 400 true api_key_helper
pf() {   # pf [env...]: a launch up to claude. o = its output, RC = its exit code, $T/seen = what claude saw.
  rm -f "$T/login-called" "$T/calls" "$T/seen" "$T/pids" "$T/after-env"; : > "$T/seen"
  { echo 'set -euo pipefail'; cat "$HELPERS" "$PF"
    echo 'echo "wrapper:${CLAUDE_CODE_OAUTH_TOKEN:+set}" > "$HOME/after-env"'
    echo 'echo after'; echo 'rc=0; (launch_claude --remote-control) || rc=$?; [ "$rc" != 78 ] || exit 1; exit "$rc"'; } > "$PF.run"
  o=$(cd "$PROJ" && env -i TMPDIR="$TMPDIR" PATH="$PB:$SAFE:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/pfhome" MEGAVIBE_NOW=$NOW \
      MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0 YELLOW= RED= DIM= RESET= "$@" bash "$PF.run" 2>&1); RC=$?
}
calls() { if [ -f "$T/calls" ]; then echo $(($(wc -l < "$T/calls"))); else echo 0; fi; }
record() { mkdir -p "${REC%/*}"; printf '%s %s\n' "$1" $(( $(date +%s) - $2 * 86400 )) > "$REC"; }
forget() { rm -f "$REC"; }
TOKF=MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"; NOTOK=MEGAVIBE_OAUTH_TOKEN_FILE="$T/missing"

stub <<'EOF'
echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
EOF
pf "$TOKF"
check "lapsed login + stored token: no interactive login, claude gets the token without Remote Control" '[ "$RC" = 0 ] && [ ! -e "$T/login-called" ] && [[ "$o" == *"starts on the stored long-lived token"* ]] && grep -q "^tok:set" "$T/seen" && grep -q "^args:$" "$T/seen" && [[ "$o" != *"$TOKEN"* ]]'
check "lapsed login + stored token: one status call for the whole launch" '[ "$(calls)" = 1 ]'
check "the token is not kept in the wrapper's environment" 'grep -q "^wrapper:$" "$T/after-env"'
pf "$NOTOK"
check "lapsed login, no token: the interactive login is attempted and a failure exits 1" '[ "$RC" = 1 ] && [ -e "$T/login-called" ] && [[ "$o" != *after* ]]'
pf "$TOKF" MEGAVIBE_OAUTH_TOKEN_FALLBACK=0
check "fallback switched off: the interactive login is attempted" '[ "$RC" = 1 ] && [ -e "$T/login-called" ]'

# One status result per launch: a later answer that would be slow or different is never asked for.
stub <<'EOF'
[ "$n" = 1 ] && { echo '{"loggedIn":false,"authMethod":"none"}'; exit 1; }
exec sleep 8
EOF
forget; pf "$TOKF" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "logged out, then a hang: still no login, and claude still gets the token" '[ "$RC" = 0 ] && [ ! -e "$T/login-called" ] && grep -q "^tok:set" "$T/seen" && grep -q "^args:$" "$T/seen" && [ "$(calls)" = 1 ]'
stub <<'EOF'
cat "$T/sub-soon.json"
EOF
pf "$TOKF"
check "login expiring soon: claude gets the token, one status call" '[ "$RC" = 0 ] && grep -q "^tok:set" "$T/seen" && [ "$(calls)" = 1 ]'

# A healthy answer records the method and the time, nothing about the account.
stub <<'EOF'
echo '{"loggedIn":true,"authMethod":"claude.ai","email":"someone@example.com"}'
EOF
forget; pf "$NOTOK"
check "healthy status: no login, no notice, no token" '[ "$RC" = 0 ] && [ "$o" = after ] && [ ! -e "$T/login-called" ] && grep -q "^tok:$" "$T/seen"'
check "healthy status: the method and time are recorded, nothing else" '[[ "$(cat "$REC")" =~ ^claude\.ai\ [0-9]+$ ]]'

# No answer: unknown. It is retried once with twice the bound, and never read as logged out.
stub <<'EOF'
echo $$ >> "$T/pids"; sleep 8 & echo $! >> "$T/pids"; wait; exit 1
EOF
gone() { local p; [ -s "$T/pids" ] || return 1; for p in $(cat "$T/pids"); do kill -0 "$p" 2>/dev/null && return 1; done; return 0; }
record claude.ai 2; t0=$(date +%s)
pf "$TOKF" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
took=$(( $(date +%s) - t0 ))
check "hanging status, recent claude.ai record: bounded ($took s)" '[ "$took" -lt 7 ]'
check "hanging status, recent record: starts, no login, no token" '[ "$RC" = 0 ] && [ ! -e "$T/login-called" ] && [[ "$o" == *after* ]] && grep -q "^tok:$" "$T/seen" && [[ "$o" != *"has lapsed"* ]]'
check "hanging status: tried twice, one line says so" '[ "$(calls)" = 2 ] && [ "$(printf "%s\n" "$o" | grep -c "login check timed out after 1 s, and again after 2 s")" = 1 ]'
check "hanging status: no stub child survives" 'gone'
for c in "none:none 0" "40 days old:claude.ai 40" "an API key:api_key 1"; do
  forget; [ "${c#*:}" = "none 0" ] || record ${c#*:}
  pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
  check "hanging status, no token, record ${c%%:*}: refused, one line with the remedy" '[ "$RC" = 1 ] && [ ! -s "$T/seen" ] && [ ! -e "$T/login-called" ] && [ "$(printf "%s\n" "$o" | grep -c "Refusing to launch.*MEGAVIBE_ALLOW_API_BILLING=1")" = 1 ]'
done
forget; pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 MEGAVIBE_ALLOW_API_BILLING=1
check "hanging status, API billing accepted: starts" '[ "$RC" = 0 ] && [[ "$o" == *after* ]]'
forget; pf "$TOKF" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "hanging status, no record, stored token: starts on the token" '[ "$RC" = 0 ] && grep -q "^tok:set" "$T/seen" && grep -q "^args:$" "$T/seen" && [ ! -e "$T/login-called" ] && [[ "$o" != *"$TOKEN"* ]]'
# An explicit token is a subscription token: it clears an unknown login too.
forget; pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 CLAUDE_CODE_OAUTH_TOKEN=explicit
check "hanging status, no record, explicit token: starts on it" '[ "$RC" = 0 ] && grep -q "^tok:set" "$T/seen" && grep -q "^args:--remote-control$" "$T/seen"'
# An apiKeyHelper outranks both tokens and the login, so with one configured nothing clears an unknown login.
refused() { [ "$RC" = 1 ] && [ ! -s "$T/seen" ] && [ "$(printf '%s\n' "$o" | grep -c "Refusing to launch.*MEGAVIBE_ALLOW_API_BILLING=1")" = 1 ]; }
for s in "$T/.claude/settings.json" "$PROJ/.claude/settings.json" "$PROJ/.claude/settings.local.json"; do
  echo '{"apiKeyHelper":"/bin/helper"}' > "$s"; n=${s#"$T"/}
  record claude.ai 1; pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
  check "apiKeyHelper in $n, recent record: refused" 'refused'
  forget; pf "$TOKF" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
  check "apiKeyHelper in $n, stored token: refused" 'refused'
  pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 CLAUDE_CODE_OAUTH_TOKEN=explicit
  check "apiKeyHelper in $n, explicit token: refused" 'refused'
  rm -f "$s"
done
echo '{"apiKeyHelper":"/bin/helper"}' > "$T/.claude/settings.json"; record claude.ai 1
pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 MEGAVIBE_ALLOW_API_BILLING=1
check "apiKeyHelper, API billing accepted: starts" '[ "$RC" = 0 ] && [[ "$o" == *after* ]]'
echo '{"apiKeyHelper":""}' > "$T/.claude/settings.json"
pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "an empty apiKeyHelper is none" '[ "$RC" = 0 ] && printf "%s\n" "$o" | grep -qx after'
echo '{"apiKeyHelper":"/bin/helper"}' > "$T/.claude/settings.json"
stub <<'INNER'
echo '{"loggedIn":true,"authMethod":"claude.ai"}'
INNER
pf "$NOTOK"
check "an answered status: the settings are not consulted" '[ "$RC" = 0 ] && [ "$o" = after ]'
rm -f "$T/.claude/settings.json"

# A slow first answer is not unknown.
stub <<'EOF'
[ "$n" = 1 ] && exec sleep 8
cat "$T/key.json"
EOF
forget; pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "slow once: the second answer is used, after one line about the retry" '[ "$RC" = 0 ] && [[ "$o" == *"trying once more"* ]] && [[ "$o" != *"timed out"* ]] && [ "$(calls)" = 2 ] && grep -q "^api_key_helper " "$REC"'

# The re-check after a login attempt is bounded the same way and is not a failed login.
stub <<'EOF'
[ "$n" = 1 ] && { echo '{"loggedIn":false}'; exit 1; }
exec sleep 8
EOF
: > "$T/login-ok"; forget
pf MEGAVIBE_OAUTH_TOKEN_FALLBACK=0 MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 MEGAVIBE_ALLOW_API_BILLING=1
check "hanging re-check after login: bounded, not a failed login" '[ "$RC" = 0 ] && [ -e "$T/login-called" ] && [[ "$o" == *after* ]] && [[ "$o" != *"Login failed"* ]]'
rm -f "$T/login-ok"

# A temporary directory that cannot be used does not remove the bound.
stub <<'EOF'
exec sleep 8
EOF
record claude.ai 1; t0=$(date +%s)
pf "$NOTOK" TMPDIR="$T/nowhere" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
took=$(( $(date +%s) - t0 ))
check "unusable TMPDIR: still bounded ($took s)" '[ "$took" -lt 7 ] && [ "$RC" = 0 ] && [[ "$o" == *"timed out"* ]]'
cp "$REC" "$T/rec.keep"; chmod 555 "$T/pfhome"; t0=$(date +%s)
pf "$NOTOK" TMPDIR="$T/nowhere" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
took=$(( $(date +%s) - t0 )); chmod 755 "$T/pfhome"
check "no place for a temporary file: unknown at once, no unbounded call ($took s)" '[ "$took" -lt 5 ] && [ "$(calls)" = 0 ] && [[ "$o" == *"no temporary file"* ]]'

# The checker itself: what a timed-out status call printed is not an answer.
stub <<'EOF'
echo '{"loggedIn":false}'; exec sleep 8
EOF
acheck() { : > "$T/calls"; o=$(env -i TMPDIR="$TMPDIR" PATH="$PB:$SAFE:/usr/bin:/bin" HOME="$T" "$@" bash "$REPO/scripts/claude-auth-check.sh" 24 2>&1); RC=$?; }
acheck MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "checker: partial output of a timed-out call is discarded (exit $RC)" '[ "$RC" = 2 ] && [[ "$o" != *"not logged in (claude auth status)"* ]]'
stub <<'EOF'
echo '{"loggedIn":false}'; exit 1
EOF
acheck
check "checker: a completed exit 1 with JSON still says logged out" '[ "$RC" = 1 ] && [[ "$o" == *"not logged in (claude auth status)"* ]]'

# A refusal comes before a restart pickup is consumed.
printf '#!/bin/sh\necho "$@" >> "%s/replaced"\n' "$T" > "$PH/restart.sh"; echo '{"sessionId":"abc"}' > "$T/marker"
stub <<'INNER'
exec sleep 8
INNER
forget; rm -f "$T/replaced"
pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 MEGAVIBE_RESTART_PICKUP=g MEGAVIBE_RESTART_MARKER="$T/marker"
check "refused start: the restart pickup is not consumed" '[ "$RC" = 1 ] && [ ! -e "$T/replaced" ]'
record claude.ai 1
pf "$NOTOK" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 MEGAVIBE_RESTART_PICKUP=g MEGAVIBE_RESTART_MARKER="$T/marker"
check "allowed start: the pickup is consumed" '[ "$RC" = 0 ] && grep -qx "replace abc" "$T/replaced"'

# A name the user has exported (or `allexport`) must not carry the token into any child.
LB="$T/leakbin"; mkdir -p "$LB"
spy='for n in raw tok v _tok; do eval "x=\${$n:-}"; [ "$x" = "$SPY" ] && echo "$n in ${0##*/}" >> "$LEAKS"; done'
printf '#!/bin/sh\n%s\ncase "$*" in *" -w") echo "$STORED"; exit 0 ;; esac\nexit 44\n' "$spy" > "$LB/security"
printf '#!/bin/sh\n%s\nexec /usr/bin/base64 "$@"\n' "$spy" > "$LB/base64"
chmod +x "$LB/security" "$LB/base64"
B64="b64:$(printf '%s' "$TOKEN" | base64 | tr -d '\n')"
for how in "raw=x tok=x v=x" "SHELLOPTS=allexport"; do
  for pair in "$TOKEN $TOKEN" "$B64 $B64"; do
    : > "$T/leaks"
    out=$(env -i TMPDIR="$TMPDIR" PATH="$LB:$SAFE:/usr/bin:/bin" HOME="$T" LEAKS="$T/leaks" STORED="${pair% *}" SPY="${pair#* }" $how bash "$REPO/scripts/oauth-token-fallback.sh" --lookup 2>/dev/null)
    check "helper, $how, ${pair:0:4}: token printed, no child sees it under a variable" '[ "$out" = "$TOKEN" ] && [ ! -s "$T/leaks" ]'
  done
done
stub <<'INNER'
echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
INNER
printf '#!/bin/sh\n[ "${_tok:-}" = "$SPY" ] && echo "_tok in restart" >> "$LEAKS"\n[ "${_tok:-}" = "$SPY" ] || echo ran >> "$LEAKS.ran"\n' > "$PH/restart.sh"
for how in "_tok=x" "SHELLOPTS=allexport"; do
  rm -f "$T/leaks" "$T/leaks.ran"
  pf "$TOKF" LEAKS="$T/leaks" SPY="$TOKEN" MEGAVIBE_RESTART_PICKUP=g MEGAVIBE_RESTART_MARKER="$T/marker" $how
  check "launcher, $how: the token is not in the restart helper's environment" '[ "$RC" = 0 ] && grep -q "^tok:set" "$T/seen" && [ -s "$T/leaks.ran" ] && [ ! -s "$T/leaks" ]'
done
stub <<'INNER'
echo '{"loggedIn":false}'; exit 1
INNER
acheck SHELLOPTS=errexit
check "checker under an exported errexit: a logged-out answer is still reported (exit $RC)" '[ "$RC" = 1 ] && [[ "$o" == *"not logged in (claude auth status)"* ]]'
stub <<'INNER'
exec sleep 8
INNER
acheck SHELLOPTS=errexit MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1
check "checker under an exported errexit: a timeout is still unknown (exit $RC)" '[ "$RC" = 2 ]'

# Without perl there is no bound: the status is still read as before.
NP="$T/noperl"; mkdir -p "$NP"
for c in bash sh jq cat mktemp date mkdir wc cksum tr dirname; do ln -s "$(command -v "$c")" "$NP/$c"; done
ln -s /bin/rm "$NP/rm"; cp "$SAFE/security" "$NP/security"
stub <<'EOF'
echo '{"loggedIn":true,"authMethod":"claude.ai"}'
EOF
pf PATH="$PB:$NP"
check "no perl: a healthy status is still read, no login" '[ "$RC" = 0 ] && [ "$o" = after ] && [ ! -e "$T/login-called" ]'
stub <<'EOF'
echo '{"loggedIn":false,"authMethod":"none"}'; exit 1
EOF
pf PATH="$PB:$NP"
check "no perl: a logged-out status still opens the login" '[ "$RC" = 1 ] && [ -e "$T/login-called" ]'

# A launcher started from inside a fallback session inherits the token. It is the launcher's own, not the
# user's explicit value: drop it and decide again. An explicit value stays.
stub <<'EOF'
echo '{"loggedIn":true,"authMethod":"claude.ai"}'
EOF
pf CLAUDE_CODE_OAUTH_TOKEN="$TOKEN" MEGAVIBE_OAUTH_TOKEN_SOURCE=fallback "$TOKF"
check "an inherited fallback token is dropped before the login check" '[ "$RC" = 0 ] && grep -q "^tok:$" "$T/seen" && grep -q "^args:--remote-control$" "$T/seen"'
pf CLAUDE_CODE_OAUTH_TOKEN=explicit
check "an explicit token is kept" '[ "$RC" = 0 ] && grep -q "^tok:set" "$T/seen" && grep -q "^args:--remote-control$" "$T/seen"'
check "the default bound is 15 s" 'grep -q "MEGAVIBE_CLAUDE_STATUS_TIMEOUT:-15" "$REPO/megavibe"'
check "the only unbounded status call left is the no-perl one" '[ "$(grep -v "^[[:space:]]*#" "$REPO/megavibe" | grep -c "claude auth status 2>")" = 1 ]'

# Both script lists carry the new script (the launcher sync and setup.sh must stay in step).
check "launcher sync list names the script" 'grep -q "\"\$REPO_DIR/scripts/oauth-token-fallback.sh\"" "$REPO/megavibe"'
check "setup.sh names the script" 'grep -q "scripts/oauth-token-fallback.sh" "$REPO/setup.sh"'

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
