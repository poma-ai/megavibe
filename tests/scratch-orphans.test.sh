#!/bin/bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/mv-o.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" TMPDIR="$T/tmp" TEST_ROOT="$T/root" TEST_ALIAS="$T/alias" TEST_USER_TEMP="$T/user-temp"
S="$HOME/.megavibe/scripts"
OWN="$S/scratch-own.sh"
TMP_HOOK="$REPO/template/.claude/hooks/scratch-tmpdir.sh"
HOOK="$REPO/template/.claude/hooks/scratch-orphans.sh"
mkdir -p "$S" "$T/bin" "$HOME/.claude/sessions" "$TMPDIR" "$T/.agent" "$T/outside/-project/00000000-0000-0000-0000-00000000000e"
ln -s "$T/outside" "$TEST_ALIAS"
# Isolate both discovery mechanisms so the test cannot sweep live scratch or pytest state.
sed '/^def system_temp():/,/^$/c\
def system_temp():\
    return os.environ["TEST_USER_TEMP"]\
\
' "$REPO/scripts/scratch-own.sh" > "$OWN"
cat > "$S/scratch-root.sh" <<'ROOTS'
#!/bin/bash
case "$1" in
  roots) printf '%s\n' "$TEST_ROOT" "$TEST_ALIAS" ;;
  base) printf '%s\n' "$TMPDIR" ;;
esac
ROOTS
chmod +x "$OWN" "$S/scratch-root.sh"
P="$TEST_ROOT/-project"
Y="$TEST_USER_TEMP/pytest-of-$(id -un)"
current=00000000-0000-0000-0000-000000000001
live=00000000-0000-0000-0000-000000000002
idle=00000000-0000-0000-0000-000000000003
dead=00000000-0000-0000-0000-000000000004
reused=00000000-0000-0000-0000-000000000005
recent=00000000-0000-0000-0000-000000000006
orphan=00000000-0000-0000-0000-000000000007
old_parent=00000000-0000-0000-0000-000000000008
guarded=00000000-0000-0000-0000-000000000009
linked=00000000-0000-0000-0000-00000000000A
foreign=00000000-0000-0000-0000-00000000000b
foreign_child=00000000-0000-0000-0000-00000000000c
hook_orphan=00000000-0000-0000-0000-00000000000d
mkdir -p "$P"/{$current,$live,$idle,$dead,$reused,$recent,$orphan,$old_parent,$guarded/nested,-odd,$linked} "$TEST_ROOT/free-folder/notes" \
  "$TEST_ROOT/t"/{tempdead,tempidle,badmark0} "$Y"/{pytest-0,pytest-1,pytest-2,pytest-not-number}
printf '%s\n' tempdead-session > "$TEST_ROOT/t/tempdead/.sid"
printf '%s\n' tempidle-session > "$TEST_ROOT/t/tempidle/.sid"
printf '%s\n' another-session > "$TEST_ROOT/t/badmark0/.sid"
touch "$P/$guarded/nested/.keep" "$T/outside/data" "$Y"/pytest-{0,1,2}/fixture
ln -s "$T/outside" "$P/$linked/external"
ln -s pytest-2 "$Y/pytest-current"
export TEST_START='Mon Nov 23 15:31:16 2026'
cat > "$T/bin/ps" <<'PS'
#!/bin/bash
if [[ "$1" = -U ]]; then
  [[ $# = 4 && "$2" = "$(id -u)" && "$3" = -o && "$4" = pid=,comm= && "${LC_ALL:-}" = C ]] || exit 2
  case "${TEST_PS_MODE:-}" in
    failed) exit 1 ;;
    malformed) echo 'invalid process row'; exit 0 ;;
    timeout) exec sleep 10 ;;
    extra) printf '%s\n' '2147483647 claude' ;;
  esac
  if [[ -n "${TEST_CLAUDE_PID:-}" ]]; then
    printf '  %s /path with spaces/claude\n' "$TEST_CLAUDE_PID"
  fi
  printf '%s\n' '2147483646 claude-helper'
  exit 0
fi
if [[ "${TZ:-}" = UTC ]]; then
  printf '%s\n' "$TEST_START"
else
  printf '%s\n' "Mon Nov 23 16:31:16 2026"
fi
PS
# The real lsof can need longer than the sweep's one second on a busy machine. The answer is
# fixed here: pytest-1 is in use, every other run is not; TEST_LSOF_SLOW never answers in time.
{ printf '#!/bin/bash\n[ "$1" = +D ] || exec %q "$@"\n' "$(command -v lsof || echo false)"
  printf '[ -z "${TEST_LSOF_SLOW:-}" ] || exec sleep 5\n[ $# = 2 ] || exit 3\ncase "$2" in */pytest-1) echo in-use ;; *) exit 1 ;; esac\n'; } > "$T/bin/lsof"
chmod +x "$T/bin/ps" "$T/bin/lsof"
export PATH="$T/bin:$PATH"
export TZ=UTC
start=$TEST_START
record() { jq -n --arg sid "$1" --argjson pid "$2" --arg start "$3" \
  '{sessionId:$sid,pid:$pid,procStart:$start}' > "${RECORD_DIR:-$HOME/.claude/sessions}/$1.json"; }
# Give each regression its own scratch root so all failures are visible in one run.
unset CLAUDE_CONFIG_DIR CLAUDE_ENV_FILE
bash -c 'exit 0' &
dead_pid=$!
wait "$dead_pid"
failures=0
for scenario in timezone custom sibling registered missing-config missing-sessions invalid-start invalid-custom invalid-dead invalid-dead-type invalid-registry-dir attribution; do
  (
    export TEST_ROOT="$T/$scenario" TEST_USER_TEMP="$T/$scenario-no-pytest"
    target="$TEST_ROOT/-project/$live"
    record_dir="$HOME/.claude/sessions"
    case "$scenario" in
      timezone) export TZ=Europe/Berlin ;;
      custom|invalid-custom)
        export CLAUDE_CONFIG_DIR="$T/custom-config"
        record_dir="$CLAUDE_CONFIG_DIR/sessions"
        ;;
      registered|missing-*|invalid-registry-dir) record_dir="$HOME/.config/claude-$scenario/sessions" ;;
      sibling) record_dir="$HOME/.claude-work/sessions" ;;
      attribution) target="$TEST_ROOT/-personal-notes/notes" ;;
    esac
    mkdir -p "$target" "$record_dir"
    if [[ "$record_dir" = "$HOME/.config/"* ]]; then
      for attempt in 1 2; do
        CLAUDE_CONFIG_DIR="${record_dir%/sessions}" MEGAVIBE_SESSION_TMPDIR=0 bash "$TMP_HOOK" </dev/null || exit 1
      done
      registry="$HOME/.megavibe/claude-config-dirs"
      [[ $(grep -Fxc "${record_dir%/sessions}" "$registry") = 1 ]] || exit 1
      python3 -c 'import os, stat, sys; assert stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == 0o600' "$registry" || exit 1
    fi
    touch "$target/live-work"
    find "$TEST_ROOT" -exec touch -t 200001010000 {} +
    if [[ "$scenario" != attribution ]]; then
      recorded=$start
      if [[ "$scenario" = invalid-start || "$scenario" = invalid-custom ]]; then
        recorded='Mon Nov 31 15:31:16 2026'
      fi
      pid=$$
      if [[ "$scenario" = invalid-dead* ]]; then
        pid=$dead_pid
        recorded=garbage
      fi
      RECORD_DIR="$record_dir" record "$live" "$pid" "$recorded"
      if [[ "$scenario" = invalid-dead-type ]]; then
        jq '.procStart = null' "$record_dir/$live.json" > "$T/record.json"
        mv "$T/record.json" "$record_dir/$live.json"
      fi
      if [[ "$scenario" = invalid-registry-dir ]]; then
        if [[ $(id -u) != 0 ]]; then
          chmod 000 "${record_dir%/sessions}"
        else
          rm -r "$record_dir"
          touch "$record_dir"  # A non-directory sessions path cannot be read.
        fi
      fi
      case "$scenario" in
        missing-config) mv "${record_dir%/sessions}" "$T/offline-config" ;;
        missing-sessions) mv "$record_dir" "$T/offline-sessions" ;;
      esac
      if [[ "$scenario" = invalid-* ]]; then
        mkdir "$TEST_ROOT/-project/$dead"
        touch -t 200001010000 "$TEST_ROOT/-project/$dead"
      fi
    fi
    "$OWN" sweep-orphans "$current" > /dev/null 2>"$T/$scenario.report"
    if [[ "$scenario" = invalid-registry-dir ]]; then
      chmod 700 "${record_dir%/sessions}"
      rm -rf "${record_dir%/sessions}"
    fi
    if [[ "$record_dir" = "$HOME/.config/"* ]]; then rm "$registry"; fi
    rm -f "$record_dir/$live.json"
    [[ -f "$target/live-work" ]] || exit 1
    case "$scenario" in
      missing-config|missing-sessions|invalid-registry-dir)
        condition='missing registered config directory'
        case "$scenario" in
          missing-sessions) condition='missing registered sessions directory' ;;
          invalid-registry-dir)
            [[ -d "$TEST_ROOT/-project/$dead" ]] || exit 1
            condition='unreadable registered'
            ;;
        esac
        [[ $(wc -l < "$T/$scenario.report") -eq 1 ]] || exit 1
        grep -Fq "skipped session scratch sweep due to $condition" "$T/$scenario.report"
        ;;
      invalid-*)
        [[ -d "$TEST_ROOT/-project/$dead" &&
           $(cat "$T/$scenario.report") = 'scratch-own: skipped session scratch sweep due to 1 invalid session record(s)' ]] || false
        ;;
      attribution) grep -Eq '/-personal-notes/notes: [0-9]+ kB$' "$T/$scenario.report" ;;
      *) [[ ! -s "$T/$scenario.report" ]] ;;
    esac
  ) || { echo "FAIL: $scenario orphan protection" >&2; failures=1; }
done
[[ "$failures" -eq 0 ]] || exit 1

registry="$HOME/.megavibe/claude-config-dirs"
trap_config="$HOME/.config/registry-trap"
mkdir -p "$trap_config/sessions"
printf '{' > "$trap_config/sessions/damaged.json"
for scenario in symlink oversized too-many-lines torn garbage; do
  rm -f "$registry"
  case "$scenario" in
    symlink)
      printf '%s\n' "$trap_config" > "$T/registry-target"
      ln -s "$T/registry-target" "$registry"
      ;;
    oversized)
      { printf '%s\n' "$trap_config"; printf '%65536s\n' ''; } > "$registry"
      ;;
    too-many-lines)
      { printf '%s\n' "$trap_config"; printf 'garbage\n%.0s' {1..256}; } > "$registry"
      ;;
    torn)
      mkdir -p "$HOME/.config/claude-torn/sessions"
      printf '%s\n%s' "$trap_config" "$HOME/.config/claude-torn" > "$registry"
      ;;
    garbage)
      printf 'relative\n%s/sessions/damaged.json\000\n\377\n' "$trap_config" > "$registry"
      ;;
  esac
  cp "$registry" "$T/registry-before"
  CLAUDE_CONFIG_DIR="$HOME/.config/claude-new" bash "$TMP_HOOK" </dev/null
  if [[ "$scenario" = garbage || "$scenario" = torn ]]; then
    grep -Fxq "$HOME/.config/claude-new" "$registry"
    mkdir -p "$HOME/.config/claude-new/sessions"
  else
    cmp "$T/registry-before" "$registry"
    if [[ "$scenario" = symlink ]]; then [[ -L "$registry" ]] || false; fi
  fi
  TEST_ROOT="$T/attribution" TEST_USER_TEMP="$T/no-pytest" \
    "$OWN" sweep-orphans "$current" >/dev/null 2>"$T/registry-report"
  if [[ "$scenario" = garbage ]]; then
    grep -Eq '/-personal-notes/notes: [0-9]+ kB$' "$T/registry-report"
    if grep -q 'invalid session record' "$T/registry-report"; then exit 1; fi
  else
    # An untrustworthy registry (symlink, over its limits) fails safe: the session sweep is skipped.
    grep -q 'invalid session record' "$T/registry-report"
  fi
done
rm "$registry"
record "$live" "$$" "$start"
record "$idle" "$$" "$start"
record tempidle-session "$$" "$start"
record "$reused" "$$" 'Thu Jan 1 00:00:00 1970'
record "$dead" "$dead_pid" "$start"
if [[ $(id -u) = 0 ]]; then
  mkdir "$P/$foreign" "$P/$foreign_child"
  touch "$P/$foreign_child/fixture"
  chown 1 "$P/$foreign" "$P/$foreign_child/fixture"
fi
python3 - "$TEST_ROOT" "$T/outside" "$Y" <<'PY'
import os, sys
for top in sys.argv[1:]:
    for root, dirs, files in os.walk(top, topdown=False):
        for path in [root] + [os.path.join(root, name) for name in dirs + files]:
            os.utime(path, (946684800, 946684800), follow_symlinks=False)
PY
touch "$P/$recent" "$P/$live" "$P/$old_parent/new-child" "$Y/pytest-2/fixture"
exec 9< "$Y/pytest-1/fixture"
MEGAVIBE_SCRATCH_ORPHAN_HOURS=0 "$OWN" sweep-orphans "$current"
[[ -d "$P/$dead" && -d "$Y/pytest-0" ]] || false
damaged="$HOME/.claude/sessions/damaged.json"
printf '{"sessionId":' > "$damaged"
TEST_LSOF_SLOW=1 "$OWN" sweep-orphans "$current" >/dev/null 2>"$T/slow-report" || true
[[ -d "$Y/pytest-0" ]] || { echo "FAIL: pytest run removed although lsof did not answer" >&2; exit 1; }
"$OWN" sweep-orphans "$current" >/dev/null 2>"$T/damaged-report"
[[ -d "$P/$dead" && -d "$TEST_ROOT/t/tempdead" ]] || {
  echo "FAIL: session scratch removed with a damaged record" >&2
  exit 1
}
[[ $(cat "$T/damaged-report") = 'scratch-own: skipped session scratch sweep due to 1 invalid session record(s)' ]] || exit 1
if command -v lsof >/dev/null; then [[ ! -e "$Y/pytest-0" ]] || exit 1; fi
rm "$damaged"
export TEST_CLAUDE_PID=$$
mkdir -p "$Y/pytest-0"
touch -t 200001010000 "$Y/pytest-0"
for mode in extra failed malformed timeout; do
  TEST_PS_MODE="$mode" "$OWN" sweep-orphans "$current" >/dev/null 2>"$T/$mode-report"
  [[ -d "$P/$dead" && -d "$TEST_ROOT/t/tempdead" ]] || {
    echo "FAIL: session scratch removed with process scan mode $mode" >&2
    exit 1
  }
  case "$mode" in
    extra) reason='1 unrecorded Claude process(es)' ;;
    *) reason='inconclusive Claude process scan' ;;
  esac
  [[ $(cat "$T/$mode-report") = "scratch-own: skipped session scratch sweep due to $reason" ]] || false
done
if command -v lsof >/dev/null; then [[ ! -e "$Y/pytest-0" ]] || exit 1; fi
rc=0
out=$("$OWN" sweep-orphans "$current" 2>"$T/report") || rc=$?
if [[ $(id -u) != 0 ]]; then [[ $rc = 0 ]] || false; else [[ $rc = 4 ]] || false; fi
[[ "$out" =~ ^freed\ [0-9]+\ MB\ from\ 5\ ended\ sessions$ ]] || false
grep -Eq 'free-folder.*[0-9]+ kB' "$T/report"
for sid in "$current" "$live" "$idle" "$recent" "$old_parent" "$guarded" -odd; do [[ -d "$P/$sid" ]] || false; done
for sid in "$dead" "$reused" "$orphan" "$linked"; do [[ ! -e "$P/$sid" ]] || exit 1; done
[[ -d "$TEST_ROOT/free-folder/notes" && -f "$T/outside/data" && -d "$TEST_ALIAS/-project/00000000-0000-0000-0000-00000000000e" ]] || false
[[ ! -e "$TEST_ROOT/t/tempdead" && -d "$TEST_ROOT/t/tempidle" && -d "$TEST_ROOT/t/badmark0" ]] || false
if [[ $(id -u) = 0 ]]; then [[ -d "$P/$foreign" && -f "$P/$foreign_child/fixture" ]] || false; fi
[[ -d "$Y/pytest-1" && -d "$Y/pytest-2" && -L "$Y/pytest-current" && -d "$Y/pytest-not-number" ]] || false
if command -v lsof >/dev/null; then [[ ! -e "$Y/pytest-0" ]] || false; else [[ -d "$Y/pytest-0" ]] || false; fi
exec 9<&-
unset TEST_CLAUDE_PID
rm "$HOME/.claude/sessions/"*.json
rmdir "$HOME/.claude/sessions"
export CLAUDE_CONFIG_DIR="$T/absent-config" TEST_ROOT="$T/zero-live"
P="$TEST_ROOT/-project"
mkdir -p "$P/$hook_orphan"
[[ -z $(cd "$TMPDIR" && printf '{"session_id":"%s"}\n' "$current" | bash "$HOOK") ]] || false
touch -t 200001010000 "$P/$hook_orphan"
(cd "$T" && printf '{"session_id":"%s"}\n' "$current" | bash "$HOOK") | grep -q 'freed .* from 1 ended sessions'
[[ ! -e "$P/$hook_orphan" ]] || false
printf '#!/bin/bash\nexec sleep 30\n' > "$OWN"
python3 - "$HOOK" "$T" <<'PY'
import subprocess, sys
result = subprocess.run(["bash", sys.argv[1]], cwd=sys.argv[2], timeout=8,
                        input=b'{"session_id":"current"}', capture_output=True)
assert result.returncode == 0 and not result.stdout, result
PY
echo 'PASS: orphan age, liveness, safety, pytest class and hook deadline'
