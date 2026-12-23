#!/bin/bash
# /bin/bash tests/launcher-auth.test.sh
# The login decision, through the whole installed launcher with stubbed claude and security: made once, in the
# directory Claude starts in, and a start that depends on the stored token never goes on without it.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/launcher-auth.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
LOCK_PID=
cleanup() { if [ -n "$LOCK_PID" ]; then kill "$LOCK_PID" 2>/dev/null; wait "$LOCK_PID" 2>/dev/null; fi; rm -rf "$T"; }
trap cleanup EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; sed 's/^/    /' "$T/out" | tail -12; fi; }
TOKEN="sk-ant-oat01-EXAMPLE-token-that-must-never-reach-stderr-0000"   # EXAMPLE: the leak scanner's placeholder convention

export HOME="$T/home" MEGAVIBE_HOME="$T/install" PATH="$T/bin:/usr/bin:/bin:$(dirname "$(command -v jq)")"
export TMPDIR="$T/tmp" MEGAVIBE_ROUTER=0 MEGAVIBE_STYLE=0 GIT_CONFIG_NOSYSTEM=1 MEGAVIBE_DISK_CRIT_GB=8
export MEGAVIBE_SCRATCH_FOLLOWS_PROJECT=0
unset CLAUDE_CONFIG_DIR CLAUDE_CODE_OAUTH_TOKEN MEGAVIBE_OAUTH_TOKEN_SOURCE MEGAVIBE_OAUTH_TOKEN_FILE \
  MEGAVIBE_PARALLEL_BRANCH MEGAVIBE_PARALLEL_STASH MEGAVIBE_PROJECT_VOLUME MEGAVIBE_ALLOW_CRITICAL_DISK BASH_ENV \
  MEGAVIBE_USER_SETTINGS MEGAVIBE_ALLOW_API_BILLING ANTHROPIC_API_KEY
mkdir -p "$HOME/.claude" "$HOME/.Trash" "$MEGAVIBE_HOME/scripts" "$T/bin" "$TMPDIR"
printf 'megavibe-v3\n' > "$HOME/.claude/CLAUDE.md"
cp "$REPO/megavibe" "$MEGAVIBE_HOME/megavibe"
for s in project-storage.py disk-watch.sh oauth-token-fallback.sh claude-auth-check.sh; do cp "$REPO/scripts/$s" "$MEGAVIBE_HOME/scripts/"; done
: > "$MEGAVIBE_HOME/init.sh"
date +%s > "$MEGAVIBE_HOME/.last-update-check"
printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted on"\necho "fixture 209715200 104857600 104857600 50%% /"\n' > "$T/bin/df"
# claude: `auth status` behaves as $STATUS says; anything else is the session and is recorded.
cat > "$T/bin/claude" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "auth status")
    case "$STATUS" in
      lapsing) echo '{"loggedIn":true,"authMethod":"claude.ai","loginExpiresAt":1000000001}' ;;
      out) echo '{"loggedIn":false,"authMethod":"none"}'; exit 1 ;;
      hang) echo call >> "$T_DIR/status-calls"; exec sleep 8 ;;
      *) echo "{\"loggedIn\":true,\"authMethod\":\"$STATUS\"}" ;;
    esac ;;
  "auth login") echo login >> "$T_DIR/login"; exit 1 ;;
  *) { echo "tok:${CLAUDE_CODE_OAUTH_TOKEN:+set}"; echo "args:$*"; echo "cwd:$PWD"; } > "$T_DIR/session" ;;
esac
STUB
# security: the value is found the first $LOOKUPS times it is asked for.
cat > "$T/bin/security" <<'STUB'
#!/bin/bash
case " $* " in *" -w "*) ;; *) exit 44 ;; esac
echo x >> "$T_DIR/lookups"
if [ $(($(wc -l < "$T_DIR/lookups"))) = "${SLOW_AT:-0}" ]; then : > "$T_DIR/slow"; sleep 4; fi
[ $(($(wc -l < "$T_DIR/lookups"))) -le "${LOOKUPS:-0}" ] || exit 44
echo "$T_TOKEN"
STUB
cat > "$T/bin/ps" <<'STUB'
#!/bin/bash
if [ "$*" = "-p $LOCK_PID -o comm=" ]; then echo claude; else exec /bin/ps "$@"; fi
STUB
chmod +x "$T/bin/"*
export T_DIR="$T" T_TOKEN="$TOKEN"
sleep 300 & LOCK_PID=$!; export LOCK_PID

N=0
project() {   # project: a fresh git project as the current directory, a fresh install state and config
  N=$((N + 1)); rm -rf "$MEGAVIBE_HOME/state" "$HOME/.claude/settings.json"
  git init -q "$T/p$N"; cd "$T/p$N" || exit 2
  git config user.name Test; git config user.email test@example.invalid
  echo x > tracked; git add tracked; git commit -qm Initial
}
launch() {   # launch STATUS LOOKUPS [args...]: RC, $T/out, $T/session
  local st="$1" lk="$2"; shift 2
  rm -f "$T/session" "$T/lookups" "$T/login" "$T/status-calls"
  STATUS="$st" LOOKUPS="$lk" MEGAVIBE_CLAUDE_STATUS_TIMEOUT=1 bash "$MEGAVIBE_HOME/megavibe" "$@" </dev/null > "$T/out" 2>&1; RC=$?
}
refused() { [ "$RC" = 1 ] && [ ! -e "$T/session" ] && [ ! -e "$T/login" ] && [ "$(grep -c 'Refusing to launch' "$T/out")" = 1 ]; }
started() { [ "$RC" = 0 ] && grep -q "^tok:$1\$" "$T/session" 2>/dev/null; }
busy() { mkdir -p .agent/.session-lock.d; printf '{"pid":%s}\n' "$LOCK_PID" > .agent/.session-lock.d/metadata.json; }

project; launch out 9
check "logged out, stored token: starts on it, no login, no Remote Control" 'started set && [ ! -e "$T/login" ] && ! grep -q remote-control "$T/session"'
project; launch out 1
check "logged out, the token readable only at the login step: refused, never started without it" 'refused'
project; launch hang 1
check "unknown login, no record: one lookup, starts on the token" 'started set && [ "$(($(wc -l < "$T/lookups")))" = 1 ]'
project; launch hang 0
check "unknown login, no record, no token: refused" 'refused'
check "the retry is announced, so the wait is not silent" '[ "$(grep -c "trying once more" "$T/out")" = 1 ]'
project; launch hang 0 --resume abc
check "the resume path propagates the refusal" 'refused'
project; launch claude.ai 0; launch hang 0
check "unknown login after a claude.ai one: starts" 'started ""'
CLAUDE_CONFIG_DIR="$T/other-config" launch hang 0
check "the record belongs to one config directory" 'refused'
project; launch third_party 0; launch hang 0
check "unknown login after a third-party one: starts, with the notice" 'started "" && grep -q "third-party provider" "$T/out"'
project; launch claude.ai 0; echo '{"apiKeyHelper":"/bin/helper"}' > "$HOME/.claude/settings.json"; echo '{}' > "$T/model.json"
MEGAVIBE_USER_SETTINGS="$T/model.json" launch hang 0
check "MEGAVIBE_USER_SETTINGS does not hide the user settings Claude reads" 'refused'

# The destination of a parallel branch is what Claude reads.
project; base=$(git symbolic-ref --short HEAD)
git checkout -qb other; mkdir -p .claude; echo '{"apiKeyHelper":"/bin/helper"}' > .claude/settings.json
git add -f .claude/settings.json; git commit -qm helper; git checkout -q "$base"; busy
launch claude.ai 0 --parallel-branch=none-yet --no-stash
check "a parallel launch works here" 'started ""'
launch hang 0 --parallel-branch=other --no-stash
check "apiKeyHelper only in the destination branch: refused" 'refused'
launch out 9 --parallel-branch=other --no-stash
check "logged out, stored token, apiKeyHelper only in the destination branch: refused" 'refused'
MEGAVIBE_ALLOW_API_BILLING=1 launch out 9 --parallel-branch=other --no-stash
check "the same with API billing accepted: starts on the token" 'started set'

# A relative config directory is a different one in every folder.
project; CLAUDE_CONFIG_DIR=config launch claude.ai 0; CLAUDE_CONFIG_DIR=config launch hang 0
check "relative config directory: the record serves the same folder" 'started ""'
git init -q "$T/elsewhere"; cd "$T/elsewhere"; git config user.name Test; git config user.email test@example.invalid
echo x > tracked; git add tracked; git commit -qm Initial
CLAUDE_CONFIG_DIR=config launch hang 0
check "relative config directory: the same name in another folder has no record" 'refused'

project; echo "$TOKEN" > local-token; busy
MEGAVIBE_OAUTH_TOKEN_FILE=local-token launch out 0 --parallel-branch=side --no-stash
check "a relative token file is read from where the launcher was started" 'started set && ! grep -q "^cwd:$T/p$N\$" "$T/session"'

# The retry's messages name the bound it really gets (capped at 120 s), with the call itself stubbed out.
sed -n '/^read_auth_status()/,/^}/p' "$REPO/megavibe" > "$T/read_auth_status.sh"
(
  . "$T/read_auth_status.sh"
  run_bounded() { echo "$1" >> "$T/bounds"; return 124; }
  auth_tmpfile() { mktemp "$TMPDIR/auth.XXXXXX"; }
  record_auth_method() { :; }
  for t in 100 120; do MEGAVIBE_CLAUDE_STATUS_TIMEOUT=$t read_auth_status; done
) > "$T/out" 2>&1
check "the retry is bounded and announced at 120 s at most" '[ "$(tr "\n" " " < "$T/bounds")" = "100 120 120 120 " ] && [ "$(grep -c "trying once more (up to 120 s)" "$T/out")" = 2 ] && grep -q "after 100 s, and again after 120 s" "$T/out" && grep -q "after 120 s, and again after 120 s" "$T/out"'

# Ctrl-C during the status call ends the launcher; it is not a logged-out answer.
project
rm -f "$T/session" "$T/login" "$T/status-calls"
STATUS=hang python3 - "$MEGAVIBE_HOME/megavibe" "$T" > "$T/out" 2>&1 <<'PY'
import os, signal, subprocess, sys, time
launcher, tmp = sys.argv[1:]
p = subprocess.Popen(['bash', launcher], stdin=subprocess.DEVNULL, start_new_session=True,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
for _ in range(200):
    if os.path.exists(os.path.join(tmp, 'status-calls')):
        break
    time.sleep(0.05)
time.sleep(0.3)
os.killpg(p.pid, signal.SIGINT)
rc = p.wait(timeout=60)
sys.exit(rc if rc >= 0 else 128 - rc)
PY
RC=$?
check "Ctrl-C during the status call: exit 130, no login, no session (rc $RC)" '[ "$RC" = 130 ] && [ ! -e "$T/login" ] && [ ! -e "$T/session" ]'

# Ctrl-C while the token is read from a slow Keychain: at the login step and in the last step before Claude.
for case in "out 1:" "out 2:" "out 2:--resume abc" "lapsing 1:"; do
  project
  : > "$T/lookups"; mv "$T/lookups" "$T/lookups.old"
  [ ! -e "$T/slow" ] || mv "$T/slow" "$T/slow.old"
  [ ! -e "$T/session" ] || mv "$T/session" "$T/session.old"
  # shellcheck disable=SC2086
  at=${case%%:*}
  STATUS="${at% *}" LOOKUPS=9 SLOW_AT="${at#* }" python3 - "$MEGAVIBE_HOME/megavibe" "$T" ${case#*:} > "$T/out" 2>&1 <<'PY'
import os, signal, subprocess, sys, time
launcher, tmp, args = sys.argv[1], sys.argv[2], sys.argv[3:]
p = subprocess.Popen(['bash', launcher] + args, stdin=subprocess.DEVNULL, start_new_session=True,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
for _ in range(400):
    if os.path.exists(os.path.join(tmp, 'slow')):
        break
    time.sleep(0.05)
else:
    sys.exit(99)
time.sleep(0.3)
os.killpg(p.pid, signal.SIGINT)
rc = p.wait(timeout=60)
time.sleep(5)  # longer than the stub: a survivor would have started Claude by now
sys.exit(rc if rc >= 0 else 128 - rc)
PY
  RC=$?
  check "Ctrl-C during Keychain read ${case}: Claude does not start (rc $RC)" '[ "$RC" != 99 ] && [ ! -e "$T/session" ]'
done

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
