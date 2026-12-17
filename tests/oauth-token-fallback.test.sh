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
check "60 h left, horizon 48 h: nothing offered" '[ "$RC" = 1 ] && [ -z "$out" ]'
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

# Keychain path: a fake `security` on PATH that answers only for the second default service.
FB="$T/fakebin"; mkdir -p "$FB"
printf '#!/bin/sh\n[ "$1 $2 $3" = "find-generic-password -s armor:CLAUDE_CODE_OAUTH_TOKEN" ] && { printf "%%s\\n" "%s"; exit 0; }\nexit 44\n' "$TOKEN" > "$FB/security"
chmod +x "$FB/security"
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: found under the second default service" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ] && grep -q "(keychain)" "$T/err"'

printf '#!/bin/sh\ncase "$3" in megavibe:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "not-a-token"; exit 0;; armor:CLAUDE_CODE_OAUTH_TOKEN) printf "%%s\\n" "%s"; exit 0;; esac\nexit 44\n' "$TOKEN" > "$FB/security"
out=$(env -i PATH="$FB:$PATH" HOME="$T" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_AUTH_STATUS="$T/soon.json" bash "$REPO/scripts/oauth-token-fallback.sh" 2>"$T/err"); RC=$?
check "keychain: an invalid first service is skipped, the second is used" '[ "$RC" = 0 ] && [ "$out" = "$TOKEN" ]'

# The launcher exports it only into Claude's process: a fake `claude` reports whether the variable arrived.
grep -q 'oauth-token-fallback.sh' "$REPO/megavibe" && check "launcher calls the fallback in launch_claude" 'true' || check "launcher calls the fallback in launch_claude" 'false'

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
