#!/bin/bash
# Real init/upgrade and the launcher's unchanged personal settings comparison.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/megavibe-restart-settings.XXXXXX")
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export HOME="$T/home with spaces" MEGAVIBE_INIT_SKIP_HEAL=1
export MEGAVIBE_HOME="$HOME/.megavibe" CLAUDE_CONFIG_DIR="$HOME/.claude"
unset MEGAVIBE_RESTART_PICKUP CLAUDE_PROJECT_DIR
mkdir -p "$MEGAVIBE_HOME/scripts" "$MEGAVIBE_HOME/personal"
PASS=0 FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }

# Simulate a project installed before the pickup registration existed.
cp "$REPO/init.sh" "$MEGAVIBE_HOME/init.sh"
cp "$REPO/scripts/guard-run.sh" "$REPO/scripts/project-files.py" "$MEGAVIBE_HOME/scripts/"
cp -R "$REPO/template" "$MEGAVIBE_HOME/template"
jq '.hooks.SessionStart |= (map(.hooks |= map(select(.command != ".claude/hooks/restart-pickup.sh")))
    | map(select(.hooks | length > 0)))' "$REPO/template/.claude/settings.json" \
    > "$MEGAVIBE_HOME/template/.claude/settings.json"
rm -f "$MEGAVIBE_HOME/template/.claude/hooks/restart-pickup.sh"
PROJECT="$MEGAVIBE_HOME/personal"
SETTINGS="$PROJECT/.claude/settings.json"
bash "$MEGAVIBE_HOME/init.sh" "$PROJECT" > "$T/old-init.log" 2>&1
check 'older project has no pickup hook' '[ ! -e "$PROJECT/.claude/hooks/restart-pickup.sh" ]'

# Simulate the legacy direct PreToolUse registration before re-init.
unwrap_env_guard='.hooks.PreToolUse[].hooks[].command |=
  (if contains("/env-dump-guard.sh") then ltrimstr($runner) else . end)'
runner='"$HOME/.megavibe/scripts/guard-run.sh" '
jq --arg runner "$runner" "$unwrap_env_guard" "$SETTINGS" > "$T/settings"
cp "$T/settings" "$SETTINGS"

# These commands end in a hook path: suffix expansion used to corrupt both.
mkdir -p "$PROJECT/.claude/hooks"
printf '#!/bin/bash\nexit 0\n' > "$PROJECT/.claude/hooks/custom.sh"
jq --arg status '/opt/status/.claude/hooks/status.sh' --arg custom "$PROJECT/.claude/hooks/custom.sh" '
  .statusLine = {type:"command", command:$status}
  | .hooks.UserPromptSubmit = ([{hooks:[{type:"command", command:$custom}]}] + .hooks.UserPromptSubmit)
  | .env.RESTART_SETTINGS_TEST = "preserved"
' "$SETTINGS" > "$T/settings"
cp "$T/settings" "$SETTINGS"
jq -j '.statusLine.command' "$SETTINGS" > "$T/status-before"
jq -j '.hooks.UserPromptSubmit[0].hooks[0].command' "$SETTINGS" > "$T/custom-before"
# the phase-state registrations are not what this test is about; tests/phase.test.sh asserts them explicitly
NOPHASE='(.hooks.SessionStart, .hooks.SessionEnd) |= (map(.hooks |= map(select(.command | contains("phase-state.sh") | not))) | map(select(.hooks | length > 0)))'
jq -S "$NOPHASE" "$SETTINGS" > "$T/before"

# Exercise setup's actual full-template copy, including the new hook file.
{
  for function in resolve_link atomic_install_dir; do
    sed -n "/^$function() {/,/^}/p" "$REPO/setup.sh"
  done
  sed -n '/^atomic_install_dir "\$SCRIPT_DIR\/template" /p' "$REPO/setup.sh"
} > "$T/setup-template.sh"
SCRIPT_DIR="$REPO" bash "$T/setup-template.sh"
check 'setup deploys the executable pickup hook' 'cmp -s "$REPO/template/.claude/hooks/restart-pickup.sh" "$MEGAVIBE_HOME/template/.claude/hooks/restart-pickup.sh" && [ -x "$MEGAVIBE_HOME/template/.claude/hooks/restart-pickup.sh" ]'
bash "$MEGAVIBE_HOME/init.sh" "$PROJECT" > "$T/new-init.log" 2>&1
check 're-init installs the new registered hook in an older project' 'cmp -s "$PROJECT/.claude/hooks/restart-pickup.sh" "$REPO/template/.claude/hooks/restart-pickup.sh" && [ -x "$PROJECT/.claude/hooks/restart-pickup.sh" ]'
jq -j '.statusLine.command' "$SETTINGS" > "$T/status-after"
jq -j '.hooks.UserPromptSubmit[0].hooks[0].command' "$SETTINGS" > "$T/custom-after"
check 'preserved absolute statusLine is byte-identical after re-init' 'cmp -s "$T/status-before" "$T/status-after"'
check 'preserved custom hook command is byte-identical after re-init' 'cmp -s "$T/custom-before" "$T/custom-after"'
jq -S --arg runner "$runner" \
    '.hooks.SessionStart |= map(select(any(.hooks[]; .command | contains("restart-pickup.sh")) | not))
  | '"$NOPHASE"' | '"$unwrap_env_guard" "$SETTINGS" > "$T/after"
check 'upgrade changes only the resume and environment guard registrations' 'cmp -s "$T/before" "$T/after"'
env_guard=$(jq -er '.hooks.PreToolUse[].hooks[].command | select(contains("/env-dump-guard.sh"))' "$SETTINGS")
mv "$PROJECT/.claude/hooks/env-dump-guard.sh" "$T/env-dump-guard.sh"
rc=0
bash -c "$env_guard" <<<'{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"env"}}' \
    > "$T/output" 2>&1 || rc=$?
check 'missing project environment guard blocks through the template fallback' \
    '[ "$rc" = 2 ] && grep -q "running the template copy" "$T/output" && grep -q "Blocked:" "$T/output"'
mv "$T/env-dump-guard.sh" "$PROJECT/.claude/hooks/"
cp "$SETTINGS" "$T/once"
bash "$MEGAVIBE_HOME/init.sh" "$PROJECT" > "$T/repeat-init.log" 2>&1
check 'another init leaves all settings byte-identical' 'cmp -s "$T/once" "$SETTINGS"'

# Run the actual launcher sync block twice, without launching real Claude.
awk '/^if \[ -d "\$MEGAVIBE_HOME\/personal\/\.agent"/ {copy=1} copy {print} copy && /^fi$/ {exit}' "$REPO/megavibe" > "$T/personal-sync.sh"
check 'extracted the complete launcher comparison' 'grep -q "def expand" "$T/personal-sync.sh" && grep -q "personal-init.log" "$T/personal-sync.sh"'
bash "$T/personal-sync.sh" > "$T/first-sync.log" 2>&1
check 'first launch records a successful personal sync' '[ -s "$MEGAVIBE_HOME/.personal-synced" ] && grep -q "Syncing the personal" "$T/first-sync.log"'
bash "$T/personal-sync.sh" > "$T/second-sync.log" 2>&1
check 'second launch performs no personal sync' '[ ! -s "$T/second-sync.log" ] && cmp -s "$T/once" "$SETTINGS"'

# A fresh personal assistant must also satisfy both file and settings checks.
mv "$PROJECT" "$MEGAVIBE_HOME/older personal"
mkdir -p "$PROJECT"
bash "$MEGAVIBE_HOME/init.sh" "$PROJECT" > "$T/fresh-init.log" 2>&1
bash "$T/personal-sync.sh" > "$T/fresh-sync.log" 2>&1
check 'fresh personal project satisfies the launcher comparison immediately' '[ ! -s "$T/fresh-sync.log" ]'
bash "$T/personal-sync.sh" > "$T/fresh-second.log" 2>&1
check 'fresh personal project second launch performs no sync' '[ ! -s "$T/fresh-second.log" ]'

# A pipe whose writer remains open catches any attempt to read stdin. Poison
# PATH catches jq, cat, bash or any other subprocess on the ordinary path.
python3 - "$PROJECT/.claude/hooks/restart-pickup.sh" "$T" <<'PY'
import os, pathlib, subprocess, sys
hook, tmp = map(pathlib.Path, sys.argv[1:])
poison = tmp / 'poison'
poison.mkdir()
calls = tmp / 'unexpected-subprocess'
for name in ('jq', 'cat', 'bash', 'dirname'):
    stub = poison / name
    stub.write_text('#!/bin/bash\necho called >> "$CALLS"\nexit 99\n')
    stub.chmod(0o755)
for value in (None, ''):
    env = dict(os.environ, PATH=str(poison), CALLS=str(calls))
    env.pop('MEGAVIBE_RESTART_PICKUP', None)
    if value is not None:
        env['MEGAVIBE_RESTART_PICKUP'] = value
    read, write = os.pipe()
    try:
        proc = subprocess.Popen(['/bin/bash', str(hook)], stdin=read,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        try:
            out, err = proc.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.communicate()
            raise AssertionError('ordinary resume read stdin')
        assert (proc.returncode, out, err) == (0, b'', b'')
        assert not calls.exists(), 'ordinary resume spawned a subprocess'
    finally:
        os.close(read)
        os.close(write)
PY
check 'unset and empty pickup exit silently without reading stdin or spawning jq' '[ ! -e "$T/unexpected-subprocess" ]'

command=$(jq -r '.hooks.SessionStart[] | .hooks[] | .command | select(contains("restart-pickup.sh"))' "$SETTINGS")
rc=0
MEGAVIBE_RESTART_PICKUP=pending bash -c "$command" </dev/null > "$T/output" 2>&1 || rc=$?
check 'missing restart helper is silent and exits zero' '[ "$rc" = 0 ] && [ ! -s "$T/output" ]'
cat > "$MEGAVIBE_HOME/scripts/restart.sh" <<'HELPER'
#!/bin/bash
printf 'pickup: %s %s\n' "$1" "$2"
HELPER
rc=0
(cd "$PROJECT" && MEGAVIBE_RESTART_PICKUP=pending bash -c "$command" <<<'{"source":"resume","session_id":"space-path"}') > "$T/output" 2>&1 || rc=$?
check 'installed command delegates to existing code through paths with spaces' '[ "$rc" = 0 ] && [ "$(cat "$T/output")" = "pickup: show space-path" ]'
mv "$PROJECT/.claude/hooks/on-session-start.sh" "$T/start-hook"
rc=0
MEGAVIBE_RESTART_PICKUP=pending bash -c "$command" </dev/null > "$T/output" 2>&1 || rc=$?
check 'missing startup hook in an older project is silent and exits zero' '[ "$rc" = 0 ] && [ ! -s "$T/output" ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
