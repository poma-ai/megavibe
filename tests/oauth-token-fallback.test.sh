#!/bin/bash
# /bin/bash tests/oauth-token-fallback.test.sh
# The stored long-lived token is offered only when the login is about to lapse, never when it is
# healthy, unknown, or the environment already carries one; it is never printed except on stdout
# for the launcher, and the notice on stderr never contains it.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/oauth-fb.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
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
  out=$(env -i PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$st" "$@" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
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
o2=$(env -i PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_CREDENTIALS="$T/stale-creds.json" bash "$REPO/scripts/claude-auth-check.sh" 24 --quiet 2>&1); rc2=$?
check "the stale record reads as expired to the checker (exit 1, no status marker)" '[ "$rc2" = 1 ] && [[ "$o2" != *"(claude auth status)"* ]]'
out=$(env -i PATH="$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_CREDENTIALS="$T/stale-creds.json" MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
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
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: found under the default service" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ] && grep -q "(keychain)" "$T/err"'

printf '#!/bin/sh\ncase "$3" in megavibe:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "not-a-token"; exit 0;; other:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "%s"; exit 0;; esac\nexit 44\n' "$TOKEN" > "$FB/security"
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_OAUTH_TOKEN_KEYCHAIN="megavibe:CLAUDE_CODE_OAUTH_TOKEN other:CLAUDE_CODE_OAUTH_TOKEN" MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: an invalid first service is skipped, the second is used" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

# Keychain item age: a fake `security` that answers both the value and the attributes.
mkfake() {   # mkfake MDAT: security prints the token for -w, else an attribute block carrying MDAT
  printf '#!/bin/sh\ncase "$*" in *" -w") printf "%%s\\n" "%s"; exit 0;; esac\nprintf "keychain: \\"x\\"\\n    \\"mdat\\"<timedate>=0x00  \\"%sZ\\\\000\\"\\n"\nexit 0\n' "$TOKEN" "$1" > "$FB/security"
}
mkfake 20261217110000
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "a fresh Keychain item is offered" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'
mkfake 20250101000000
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "a Keychain item older than 330 days is refused" '[ "$RC" = 1 ] && [ -z "$out" ]'
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_OAUTH_TOKEN_MAX_AGE_DAYS=9999 MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>/dev/null); RC=$?
check "the age limit is configurable" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

# The launcher: launch_claude is extracted and run with a fake claude, so the real wiring is exercised.
FN="$T/launch_claude.sh"; sed -n '/^launch_claude() {/,/^}/p' "$REPO/megavibe" > "$FN"
check "launch_claude was extracted" '[ -s "$FN" ]'
FH="$T/home/scripts"; mkdir -p "$FH"
printf '#!/bin/sh\necho "args:$*" > "%s/seen"; echo "tok:${CLAUDE_CODE_OAUTH_TOKEN:+set}" >> "%s/seen"; echo "src:${MEGAVIBE_OAUTH_TOKEN_SOURCE:-}" >> "%s/seen"\n' "$T" "$T" "$T" > "$FB/claude"; chmod +x "$FB/claude"
printf '#!/bin/sh\necho "%s"\n' "$TOKEN" > "$FH/oauth-token-fallback.sh"
launch() {   # launch [env assignments...] -- args: runs the extracted function; the fake claude records what it saw
  local e=(); while [ "$1" != "--" ]; do e+=("$1"); shift; done; shift
  : > "$T/seen"
  env -i PATH="$FB:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/home" MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0 ${e[@]+"${e[@]}"} bash -c 'set -euo pipefail; source "$1"; shift; launch_claude "$@"' _ "$FN" "$@" 2>"$T/lerr"
}
launch -- --dangerously-skip-permissions --remote-control --foo
check "fallback: the token reaches claude, --remote-control is dropped, the rest is kept" 'grep -q "^tok:set" "$T/seen" && grep -q "^src:fallback" "$T/seen" && grep -q "^args:--dangerously-skip-permissions --foo$" "$T/seen"'
check "fallback: one notice, never the token" 'grep -q "Remote Control is off" "$T/lerr" && ! grep -q "$TOKEN" "$T/lerr"'
check "fallback: exactly one notice line" '[ "$(grep -c "Remote Control is off" "$T/lerr")" = 1 ]'
# Under bash -x the token must not appear anywhere on stderr (the launcher's own trace included).
: > "$T/seen"
env -i PATH="$FB:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/home" MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0 bash -x -c 'source "$1"; shift; launch_claude "$@"' _ "$FN" --remote-control 2>"$T/xerr"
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

# The launcher's login preflight (before launch_claude): with a lapsed login and a stored token it must NOT
# open an interactive login; without a token it still does, and exits 1 when that fails.
PF="$T/preflight.sh"
sed -n '/^# Check subscription login/,/^# Barred: a launch/p' "$REPO/megavibe" | sed '$d' > "$PF"
check "the preflight block was extracted" '[ -s "$PF" ] && grep -q "claude auth login" "$PF"'
PH="$T/pfhome/scripts"; mkdir -p "$PH"; cp "$REPO/scripts/oauth-token-fallback.sh" "$REPO/scripts/claude-auth-check.sh" "$PH/"
PB="$T/pfbin"; mkdir -p "$PB"
printf '#!/bin/sh\nif [ "$1 $2" = "auth status" ]; then printf "%%s\\n" "{\\"loggedIn\\":false,\\"authMethod\\":\\"none\\"}"; exit 1; fi\nif [ "$1 $2" = "auth login" ]; then echo login >> "%s/login-called"; exit 1; fi\nexit 0\n' "$T" > "$PB/claude"; chmod +x "$PB/claude"
pf() {   # pf [env...]: runs the extracted preflight; prints "after" when it falls through, leaves the exit code in RC
  rm -f "$T/login-called"
  # The block calls the launcher's status helpers: they go in front of it, under the launcher's shell options.
  { echo 'set -euo pipefail'; sed -n '/^run_bounded() {/,/^}/p;/^read_auth_status() {/,/^}/p' "$REPO/megavibe"; cat "$PF"; } > "$PF.run"
  o=$(env -i PATH="$PB:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/pfhome" YELLOW= RED= DIM= RESET= "$@" bash -c 'source "$1"; echo after' _ "$PF.run" 2>&1); RC=$?
}
pf MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "lapsed login + stored token: no interactive login, the launch goes on" '[ "$RC" = 0 ] && [[ "$o" == *after* ]] && [ ! -e "$T/login-called" ] && [[ "$o" == *"starts on the stored long-lived token"* ]] && [[ "$o" != *"$TOKEN"* ]]'
pf MEGAVIBE_OAUTH_TOKEN_FILE="$T/missing"
check "lapsed login, no token: the interactive login is attempted and a failure exits 1" '[ "$RC" = 1 ] && [ -e "$T/login-called" ] && [[ "$o" != *after* ]]'
pf MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" MEGAVIBE_OAUTH_TOKEN_FALLBACK=0
check "fallback switched off: the interactive login is attempted" '[ "$RC" = 1 ] && [ -e "$T/login-called" ]'

# A launcher started from inside a fallback session inherits the token. It is the launcher's own, not the
# user's explicit value: drop it and decide again. An explicit value stays.
printf '\necho "tokvar:${CLAUDE_CODE_OAUTH_TOKEN:+set} src:${MEGAVIBE_OAUTH_TOKEN_SOURCE:-}"\n' > "$T/after.sh"
inherited() {   # inherited [env...]: runs the preflight, then reports what is left of the two variables
  { echo 'set -euo pipefail'; sed -n '/^run_bounded() {/,/^}/p;/^read_auth_status() {/,/^}/p' "$REPO/megavibe"; cat "$PF" "$T/after.sh"; } > "$PF.run"
  o=$(env -i PATH="$PB:/usr/bin:/bin" HOME="$T" MEGAVIBE_HOME="$T/pfhome" YELLOW= RED= DIM= RESET= "$@" bash "$PF.run" 2>&1); RC=$?
}
cp "$PB/claude" "$T/claude.loggedout"
printf '#!/bin/sh\n[ "$1 $2" = "auth status" ] && echo "{\\"loggedIn\\":true}"\nexit 0\n' > "$PB/claude"
inherited CLAUDE_CODE_OAUTH_TOKEN="$TOKEN" MEGAVIBE_OAUTH_TOKEN_SOURCE=fallback MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok"
check "an inherited fallback token is dropped before the login check" '[ "$RC" = 0 ] && [[ "$o" == *"tokvar: src:"* ]] && [[ "$o" != *"$TOKEN"* ]]'
inherited CLAUDE_CODE_OAUTH_TOKEN=explicit
check "an explicit token is kept" '[ "$RC" = 0 ] && [[ "$o" == *"tokvar:set src:"* ]]'

# A status call that never answers is bounded, reads as unknown (never as logged out) and leaves no child.
stub() { { printf '#!/bin/sh\nT="%s"\n' "$T"; cat; } > "$PB/claude"; chmod +x "$PB/claude"; }
stub <<'EOF'
if [ "$1 $2" = "auth status" ]; then echo $$ >> "$T/pids"; sleep 8 & echo $! >> "$T/pids"; wait; exit 1; fi
if [ "$1 $2" = "auth login" ]; then echo login >> "$T/login-called"; exit 1; fi
exit 0
EOF
gone() { local p; [ -s "$T/pids" ] || return 1; for p in $(cat "$T/pids"); do kill -0 "$p" 2>/dev/null && return 1; done; return 0; }
: > "$T/pids"; t0=$(date +%s)
pf MEGAVIBE_OAUTH_TOKEN_FILE="$T/tok" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=2
took=$(( $(date +%s) - t0 ))
check "hanging status: the login step returns within the bound ($took s)" '[ "$took" -lt 6 ]'
check "hanging status: no interactive login, the launch goes on" '[ "$RC" = 0 ] && [[ "$o" == *after* ]] && [ ! -e "$T/login-called" ]'
check "hanging status: one line says the check timed out" '[ "$(printf "%s\n" "$o" | grep -c "login check timed out after 2 s")" = 1 ] && [[ "$o" != *"has lapsed"* ]]'
check "hanging status: no stub child survives" 'gone'
# The re-check after a login attempt is bounded the same way and is not a failed login.
stub <<'EOF'
if [ "$1 $2" = "auth status" ]; then
  [ -e "$T/login-called" ] || { echo '{"loggedIn":false}'; exit 1; }
  echo $$ >> "$T/pids"; exec sleep 8
fi
if [ "$1 $2" = "auth login" ]; then echo login >> "$T/login-called"; fi
exit 0
EOF
: > "$T/pids"; t0=$(date +%s)
pf MEGAVIBE_OAUTH_TOKEN_FALLBACK=0 MEGAVIBE_CLAUDE_STATUS_TIMEOUT=2
took=$(( $(date +%s) - t0 ))
check "hanging re-check after login: bounded, the launch goes on ($took s)" '[ "$took" -lt 6 ] && [ "$RC" = 0 ] && [ -e "$T/login-called" ] && [[ "$o" == *after* ]] && [[ "$o" != *"Login failed"* ]] && gone'
stub <<'EOF'
if [ "$1 $2" = "auth status" ]; then echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0; fi
if [ "$1 $2" = "auth login" ]; then echo login >> "$T/login-called"; fi
exit 0
EOF
pf
check "healthy status: no login, no notice" '[ "$RC" = 0 ] && [ "$o" = after ] && [ ! -e "$T/login-called" ]'
# Without perl there is no bound: the status is still read as before.
NP="$T/noperl"; mkdir -p "$NP"
for c in bash sh jq cat mktemp; do ln -s "$(command -v "$c")" "$NP/$c"; done
ln -s /bin/rm "$NP/rm"
pf PATH="$PB:$NP"
check "no perl: a healthy status is still read, no login" '[ "$RC" = 0 ] && [ "$o" = after ] && [ ! -e "$T/login-called" ]'
cp "$T/claude.loggedout" "$PB/claude"
pf PATH="$PB:$NP"
check "no perl: a logged-out status still opens the login" '[ "$RC" = 1 ] && [ -e "$T/login-called" ]'
check "the default bound is 15 s" 'grep -q "MEGAVIBE_CLAUDE_STATUS_TIMEOUT:-15" "$REPO/megavibe"'
check "the only unbounded status call left is the no-perl one" '[ "$(grep -v "^[[:space:]]*#" "$REPO/megavibe" | grep -c "claude auth status 2>")" = 1 ]'

# Both script lists carry the new script (the launcher sync and setup.sh must stay in step).
check "launcher sync list names the script" 'grep -q "\"\$REPO_DIR/scripts/oauth-token-fallback.sh\"" "$REPO/megavibe"'
check "setup.sh names the script" 'grep -q "scripts/oauth-token-fallback.sh" "$REPO/setup.sh"'

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
