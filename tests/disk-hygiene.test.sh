#!/bin/bash
# Real Git/files in scratch HOME; simulated pressure, process and snapshot probes.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/disk-hygiene.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'task_rc=$?; if [ "$task_rc" -ne 0 ]; then for task_log in "$T/out" "$T"/worktree-*; do [ ! -f "$task_log" ] || tail -10 "$task_log"; done; fi; rm -rf "$T"; exit "$task_rc"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" TMPDIR="$T/tmp" PYTHONDONTWRITEBYTECODE=1
export CLAUDE_CODE_SESSION_ID=disk-hygiene-fixture MEGAVIBE_TRASH_MODEL=0 MEGAVIBE_TRASH_WORKER=0
export MEGAVIBE_DISK_CRIT_GB=8 MEGAVIBE_TRASH_CAP_GB=20
unset MEGAVIBE_ALLOW_CRITICAL_DISK MEGAVIBE_ALLOW_UNMEASURED_TRASH MEGAVIBE_PROJECT_VOLUME
mkdir -p "$HOME/.Trash" "$TMPDIR" "$T/bin" "$T/repo/.agent" "$MEGAVIBE_HOME/scripts"
cp "$REPO"/scripts/*.{py,sh} "$MEGAVIBE_HOME/scripts/"
cp "$REPO/megavibe" "$MEGAVIBE_HOME/megavibe"
export PATH="$T/bin:$PATH"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL="fixture$(printf '\100')example.invalid"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
REAL_DU=$(command -v du); export REAL_DU
cat > "$T/bin/df" <<'EOF'
#!/bin/bash
if [ "${FAKE_UNKNOWN:-0}" = 1 ]; then exit 1; fi
free=100000000
if [ "${FAKE_CRITICAL:-0}" = 1 ] && [ "${*: -1}" = / ]; then free=1000; fi
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 200000000 100000000 %s 50%% /\n' "$free"
EOF
cat > "$T/bin/du" <<'EOF'
#!/bin/bash
if [ "${FAKE_PARTIAL:-0}" = 1 ]; then printf '0\t%s\n' "${*: -1}"; exit 1; fi
if [ "${FAKE_TRASH:-0}" = 1 ] && [[ "${*: -1}" = */.Trash ]]; then printf '22000000\t%s\n' "${*: -1}"; else exec "$REAL_DU" "$@"; fi
EOF
cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
[ "${FAKE_GIT_BUSY:-0}" = 0 ] || echo /usr/bin/git
exit 0
EOF
cat > "$T/bin/lsof" <<'EOF'
#!/bin/bash
if [ "${FAKE_OPEN:-0}" = 1 ]; then echo 123; exit 0; fi
exit 1
EOF
cat > "$T/bin/tmutil" <<'EOF'
#!/bin/sh
# No snapshots in the initial fixture; never use the machine's real tmutil.
[ "$1" = listlocalsnapshots ]
EOF
chmod +x "$T/bin/"*
cd "$T/repo"
git init -q
echo small > note
git add note; git commit -qm initial
git init -q --bare "$T/remote.git"
git remote add origin "$T/remote.git"
git push -qu origin HEAD
SIZE="$REPO/scripts/git-size-guard.py"
INCOMING="$REPO/scripts/git-incoming.py"
DW="$REPO/scripts/disk-watch.sh"
python3 "$SIZE" worktree .
python3 - <<'PY'
from pathlib import Path
Path('large media').write_bytes(b'x' * (1024 * 1024 + 1))
PY
if MEGAVIBE_GIT_MAX_FILE_MB=1 python3 "$SIZE" worktree . >"$T/out" 2>&1; then exit 1; fi
grep -q 'file limit' "$T/out"
[ -z "$(git diff --cached --name-only)" ]
git add 'large media'
printf tiny > 'large media'
if MEGAVIBE_GIT_MAX_FILE_MB=1 python3 "$SIZE" staged . >"$T/out" 2>&1; then exit 1; fi
grep -q 'file limit' "$T/out"
git reset -q HEAD -- 'large media'
python3 - <<'PY'
from pathlib import Path
Path('batch').mkdir()
for name in ['a', 'space name', 'line\nbreak']:
    (Path('batch') / name).write_bytes(b'x' * 400000)
PY
if MEGAVIBE_GIT_MAX_DIR_MB=1 python3 "$SIZE" worktree . >"$T/out" 2>&1; then exit 1; fi
grep -q 'directory limit' "$T/out"
printf '/*\n!/.gitignore\n!/megavibe-deliverables/\n' > .gitignore
mkdir megavibe-deliverables
python3 "$SIZE" ignore-deliverables .
python3 "$SIZE" ignore-deliverables .
git check-ignore -q megavibe-deliverables/media
[ "$(grep -c '^/megavibe-deliverables$' .gitignore)" = 1 ]
# The probe must cover the directory, not just a selectively ignored file.
printf 'megavibe-deliverables\n!megavibe-deliverables/\nmegavibe-deliverables/STATUS.md\n' > .gitignore
bash "$REPO/init.sh" "$PWD" >"$T/init-one" 2>&1
git check-ignore -q megavibe-deliverables/media
cp .gitignore "$T/ignore-once"
# An upgrade must remove the registration and neutralize a cached legacy hook.
LEGACY_HOOK="$PWD/.claude/hooks/block-disk-growth.sh"
# The runner path is registered with a literal $HOME, as init writes it.
LEGACY_COMMAND="\"\$HOME/.megavibe/scripts/guard-run.sh\" \"$LEGACY_HOOK\""
printf '#!/bin/bash\nexit 2\n' > "$LEGACY_HOOK"
jq --arg command "$LEGACY_COMMAND" '.hooks.PreToolUse[0].hooks += [{type:"command", command:$command}] | .permissions.allow = ["Read"]' \
  .claude/settings.json > "$T/legacy-settings"
cp "$T/legacy-settings" .claude/settings.json
bash "$REPO/init.sh" "$PWD" >"$T/init-two" 2>&1
cmp .gitignore "$T/ignore-once"
jq -e '([.hooks.PreToolUse[].hooks[].command | contains("block-disk-growth.sh")] | any | not) and (.permissions.allow == ["Read"])' .claude/settings.json >/dev/null
FAKE_CRITICAL=1 bash -c "$LEGACY_COMMAND" </dev/null >"$T/retired-output" 2>&1
[ ! -s "$T/retired-output" ]
cp .claude/settings.json "$T/settings-once"
bash "$REPO/init.sh" "$PWD" >"$T/init-three" 2>&1
cmp .claude/settings.json "$T/settings-once"
printf 'ok: file, staged-blob, directory and actual ignore guards; idempotent init retires cached disk hooks\n'

mkdir "$T/remote.git/objects/tmp_objdir-incoming-old"
echo bytes > "$T/remote.git/objects/tmp_objdir-incoming-old/object"
# A local file URL uses Git's transport but still names a local bare repo.
# Check actual local pushes and inspection through each supported spelling.
for remote in "$T/remote.git" ../remote.git "file://$T/remote.git" "file://localhost$T/remote.git"; do
  git remote set-url origin "$remote"
  git push -q origin HEAD
  python3 "$INCOMING" report . >"$T/out"
  if ! grep -q 'git incoming: 1 directories, .* GiB total' "$T/out" || \
     ! grep -Fq "$T/remote.git/objects/tmp_objdir-incoming-old" "$T/out"; then
    printf 'FAIL: incoming report missing local remote: %s\n' "$remote"
    exit 1
  fi
done
git init -q --bare "$T/remote space.git"
mkdir "$T/remote space.git/objects/tmp_objdir-incoming-space"
echo bytes > "$T/remote space.git/objects/tmp_objdir-incoming-space/object"
remote_url=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).as_uri())' "$T/remote space.git")
git remote set-url origin "$remote_url"
git push -q origin HEAD
python3 "$INCOMING" report . >"$T/out"
grep -Fq "$T/remote space.git/objects/tmp_objdir-incoming-space" "$T/out"
# Network remotes must not be interpreted as a coincidentally existing path.
for remote in "ssh://example.invalid$T/remote.git" "https://example.invalid$T/remote.git" \
  "example.invalid:$T/remote.git" "file://example.invalid$T/remote.git"; do
  git remote set-url origin "$remote"
  python3 "$INCOMING" report . >"$T/out"
  [ ! -s "$T/out" ]
done
git remote set-url origin "file://$T/remote.git"
printf 'ok: local path and file URL incoming reports, encoded spaces and network remote exclusion\n'
# The local remote itself can be hidden behind an inaccessible parent. Do not
# let is_dir() turn that inspection failure into an apparently clean report.
mkdir "$T/private-remotes"
git init -q --bare "$T/private-remotes/origin.git"
incoming="$T/private-remotes/origin.git/objects/tmp_objdir-incoming-retained"
mkdir "$incoming"
printf bytes > "$incoming/object"
for remote in "$T/private-remotes/origin.git" "file://$T/private-remotes/origin.git"; do
  git remote set-url origin "$remote"
  chmod 000 "$T/private-remotes"
  inspection_rc=0
  python3 - "$INCOMING" "$T/private-remotes/origin.git" report . >"$T/unreadable" 2>&1 <<'PY' || inspection_rc=$?
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

script, remote, *sys.argv = sys.argv[1:]
sys.argv.insert(0, script)
original = Path.stat
def inaccessible(path, *args, **kwargs):
    if path == Path(remote):
        raise PermissionError(13, 'Permission denied', str(path))
    return original(path, *args, **kwargs)

# Root can bypass chmod(000); inject the equivalent access error there.
if os.access(Path(remote).parent, os.X_OK):
    with patch.object(Path, 'stat', inaccessible):
        runpy.run_path(script, run_name='__main__')
else:
    runpy.run_path(script, run_name='__main__')
PY
  chmod 0755 "$T/private-remotes"
  if [ "$inspection_rc" != 2 ] || ! grep -q 'git incoming: inspection incomplete:' "$T/unreadable" || \
     ! grep -Fq "$T/private-remotes/origin.git" "$T/unreadable"; then
    printf 'FAIL: inaccessible local remote must report incomplete inspection (exit %s)\n' "$inspection_rc"
    cat "$T/unreadable"
    exit 1
  fi
  [ "$(cat "$incoming/object")" = bytes ]
  python3 "$INCOMING" report . >"$T/out"
  grep -Fq "$incoming" "$T/out"
done
# Genuinely absent and non-directory local remotes retain their quiet behavior.
for remote in "$T/missing-remote.git" "$incoming/object"; do
  git remote set-url origin "$remote"
  python3 "$INCOMING" report . >"$T/out"
  [ ! -s "$T/out" ]
done
git remote set-url origin "file://$T/remote.git"
printf 'ok: inaccessible local remote reports incomplete inspection; restored, absent and file remotes handled\n'
# An unreadable objects directory is an incomplete scan, never an empty one.
# Exercise both the checkout and its local bare remote. Restore permissions
# before asserting so even a failing run can clean up its scratch fixtures.
mkdir .git/objects/tmp_objdir-incoming-unreadable
printf bytes > .git/objects/tmp_objdir-incoming-unreadable/object
for objects in "$PWD/.git/objects" "$T/remote.git/objects"; do
  chmod 0111 "$objects"
  inspection_rc=0
  python3 - "$INCOMING" "$objects" report . >"$T/unreadable" 2>&1 <<'PY' || inspection_rc=$?
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

script, objects, *sys.argv = sys.argv[1:]
sys.argv.insert(0, script)
# Root can enumerate chmod(0111) directories. Inject the same EACCES only on
# that platform; otherwise this is the actual filesystem permission failure.
def enumeration(original):
    def scan(path):
        if Path(path) == Path(objects):
            raise PermissionError(13, 'Permission denied', str(path))
        return original(path)
    return scan

if os.access(objects, os.R_OK):
    with patch('os.scandir', enumeration(os.scandir)), patch('os.listdir', enumeration(os.listdir)):
        runpy.run_path(script, run_name='__main__')
else:
    runpy.run_path(script, run_name='__main__')
PY
  chmod 0755 "$objects"
  if [ "$inspection_rc" != 2 ] || ! grep -q 'git incoming: inspection incomplete:' "$T/unreadable"; then
    printf 'FAIL: unreadable objects must report incomplete inspection (exit %s)\n' "$inspection_rc"
    cat "$T/unreadable"
    exit 1
  fi
done
[ -f .git/objects/tmp_objdir-incoming-unreadable/object ]
python3 "$INCOMING" report . >"$T/out"
grep -q 'tmp_objdir-incoming-unreadable' "$T/out"
printf 'ok: unreadable local and remote objects report incomplete inspection; readable reports recover\n'
python3 "$INCOMING" before .
mkdir "$T/remote.git/objects/tmp_objdir-incoming-own"
echo bytes > "$T/remote.git/objects/tmp_objdir-incoming-own/object"
python3 "$INCOMING" failed .
if python3 "$INCOMING" blocked . >"$T/out"; then exit 1; fi
python3 "$INCOMING" report . >>"$T/out"
if python3 "$INCOMING" trash . >"$T/no-claim" 2>&1; then exit 1; fi
[ -d "$T/remote.git/objects/tmp_objdir-incoming-own" ]
grep -q 'auto-push failed' "$T/out"; grep -q 'git incoming:' "$T/out"
python3 - "$T" <<'PY'
import os, sys, time
os.utime(sys.argv[1] + '/remote.git/objects/tmp_objdir-incoming-own', (time.time()-7200,)*2)
PY
FAKE_GIT_BUSY=1 python3 "$INCOMING" trash . --created-by-me "$T/remote.git/objects/tmp_objdir-incoming-own" >"$T/out"
[ -d "$T/remote.git/objects/tmp_objdir-incoming-own" ]
FAKE_OPEN=1 python3 "$INCOMING" trash . --created-by-me "$T/remote.git/objects/tmp_objdir-incoming-own" >"$T/out"
[ -d "$T/remote.git/objects/tmp_objdir-incoming-own" ]
python3 "$INCOMING" trash . --created-by-me "$T/remote.git/objects/tmp_objdir-incoming-own" >"$T/out"
[ ! -d "$T/remote.git/objects/tmp_objdir-incoming-own" ]
[ -d "$T/remote.git/objects/tmp_objdir-incoming-old" ]
find "$HOME/.Trash" -name object | grep -q object
python3 "$INCOMING" success .
python3 "$INCOMING" blocked .
printf 'ok: failed-push latch, incoming report, busy/open refusals, explicitly attributed Trash move and unknown preservation\n'

bash "$DW" admit "$PWD"
if FAKE_CRITICAL=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q CRITICAL "$T/out"
grep -q MEGAVIBE_ALLOW_CRITICAL_DISK "$T/out"
if FAKE_CRITICAL=1 MEGAVIBE_DISK_WATCH=0 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
if FAKE_CRITICAL=1 MEGAVIBE_ALLOW_CRITICAL_DISK=true bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
FAKE_CRITICAL=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1
grep -q 'proceeding under MEGAVIBE_ALLOW_CRITICAL_DISK=1' "$T/out"
if FAKE_UNKNOWN=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
if FAKE_UNKNOWN=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q 'cannot measure' "$T/out"
if FAKE_TRASH=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q 'Trash exceeds' "$T/out"
if FAKE_TRASH=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q 'Trash exceeds' "$T/out"
# A partial measurement is a lower bound, not a refusal (tests/trash-gate.test.sh covers
# slow and unreadable Trash, the cache and the ledger basis). The over-cap fake above was
# a complete measurement and is cached, so it would rightly still count here: clear it.
rm -f "$HOME/.megavibe/trash"/size-*
FAKE_PARTIAL=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1
grep -q 'not fully measured (measuring was incomplete' "$T/out"
FAKE_PARTIAL=1 MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1
if FAKE_CRITICAL=1 FAKE_PARTIAL=1 MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q CRITICAL "$T/out"
if FAKE_TRASH=1 MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$PWD" >"$T/out" 2>&1; then exit 1; fi
grep -q 'Trash exceeds' "$T/out"
if FAKE_CRITICAL=1 bash "$REPO/scripts/review-copy.sh" make --repo . >"$T/out" 2>&1; then exit 1; fi
grep -q 'disk admission refused: CRITICAL' "$T/out"
if find "$TMPDIR" -name 'mv-review-copy.*' | grep -q .; then exit 1; fi
COPY=$(FAKE_CRITICAL=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$REPO/scripts/review-copy.sh" make --repo . 2>"$T/out")
[ -f "$COPY/note" ]
grep -q 'proceeding under MEGAVIBE_ALLOW_CRITICAL_DISK=1' "$T/out"
printf 'ok: managed admission, explicit critical override, unreadable disk and Trash limits, direct review refusal\n'

# The real sweep entry point checks before output allocation or model calls.
cat > "$T/bin/claude" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/amass-calls"
if [ "${1:-}" = auth ]; then
  printf '{"loggedIn":true,"authMethod":"claude.ai"}\n'
else
  cat >/dev/null
  printf '{"is_error":false,"result":"F1 | P2 | note:1 | Fixture finding | Fixture reason","total_cost_usd":0}\n'
fi
EOF
chmod +x "$T/bin/claude"
export AMASS_CLAUDE="$T/bin/claude"
if FAKE_CRITICAL=1 bash "$REPO/scripts/amass.sh" run --out "$T/sweep-blocked" --provider claude --no-lens --whole 1 note >"$T/out" 2>&1; then exit 1; fi
grep -q 'disk admission refused: CRITICAL' "$T/out"
[ ! -e "$T/sweep-blocked" ] && [ ! -e "$T/bin/amass-calls" ]
FAKE_CRITICAL=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$REPO/scripts/amass.sh" run --out "$T/sweep-allowed" --provider claude --no-lens --whole 1 note >"$T/out" 2>&1
[ -f "$T/sweep-allowed/.complete" ]
grep -q 'proceeding under MEGAVIBE_ALLOW_CRITICAL_DISK=1' "$T/out"
python3 "$REPO/scripts/project-storage.py" paths "$CLAUDE_CODE_SESSION_ID" | grep -F "$T/sweep-allowed" >/dev/null
printf 'ok: direct sweep refusal before allocation and explicit override with registered output\n'

STORAGE=$(python3 "$REPO/scripts/project-storage.py" root .)
[[ "$STORAGE" = "$T/"* ]] || [[ "$STORAGE" = "$(cd "$T" && pwd -P)/"* ]] || false
COPY=$(env -u TMPDIR bash "$REPO/scripts/review-copy.sh" make --repo .)
[[ "$COPY" = "$STORAGE/"* ]] || false
env -u TMPDIR bash "$REPO/scripts/review-copy.sh" list | grep -F "$COPY" >/dev/null
python3 "$REPO/scripts/project-storage.py" paths "$CLAUDE_CODE_SESSION_ID" | grep -F "$COPY" >/dev/null
mkdir "$STORAGE/tree"
python3 "$REPO/scripts/project-storage.py" register "$STORAGE/tree"
python3 "$REPO/scripts/project-storage.py" paths "$CLAUDE_CODE_SESSION_ID" | grep -F "$STORAGE/tree" >/dev/null
bash "$DW" scratch-kb "$CLAUDE_CODE_SESSION_ID" >"$T/kb"
[ "$(cat "$T/kb")" -gt 0 ]
mkdir "$T/configured"
ALT=$(MEGAVIBE_PROJECT_VOLUME="$T/configured" python3 "$REPO/scripts/project-storage.py" root .)
[[ "$ALT" = "$T/configured/"* ]] || false
# Named worktrees retain their ordinary sibling location and enforce admission.
if FAKE_CRITICAL=1 bash "$MEGAVIBE_HOME/megavibe" worktree blocked >"$T/worktree-blocked" 2>&1; then exit 1; fi
[ ! -e "$T/repo-blocked" ]
grep -q 'disk admission refused: CRITICAL' "$T/worktree-blocked"
if git show-ref --verify --quiet refs/heads/wt/blocked; then exit 1; fi
FAKE_CRITICAL=1 MEGAVIBE_ALLOW_CRITICAL_DISK=1 bash "$MEGAVIBE_HOME/megavibe" worktree override >"$T/worktree-override" 2>&1
[ -f "$T/repo-override/.git" ]
grep -q 'proceeding under MEGAVIBE_ALLOW_CRITICAL_DISK=1' "$T/worktree-override"
bash "$MEGAVIBE_HOME/megavibe" worktree local >"$T/worktree-local" 2>&1
[ -f "$T/repo-local/.git" ]
MEGAVIBE_PROJECT_VOLUME="$T/configured" bash "$MEGAVIBE_HOME/megavibe" worktree configured >"$T/worktree-configured" 2>&1
[ -f "$ALT/worktrees/repo-configured/.git" ]
python3 "$REPO/scripts/project-storage.py" paths "$CLAUDE_CODE_SESSION_ID" | grep -F "$ALT/worktrees/repo-configured" >/dev/null

# A pre-launch receipt is attached to the actual session by SessionStart.
mkdir "$STORAGE/launch" "$STORAGE/launch/.agent"
env -u CLAUDE_CODE_SESSION_ID python3 "$REPO/scripts/project-storage.py" register "$STORAGE/launch"
(cd "$STORAGE/launch" && printf '{"session_id":"launched-session"}' | bash "$REPO/template/.claude/hooks/disk-check.sh" >/dev/null)
python3 "$REPO/scripts/project-storage.py" paths launched-session | grep -F "$STORAGE/launch" >/dev/null
python3 - "$REPO" "$PWD" <<'PYTEST'
import importlib.util, os, sys
from pathlib import Path
from unittest.mock import patch
spec = importlib.util.spec_from_file_location('storage', Path(sys.argv[1]) / 'scripts/project-storage.py')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
repo = Path(sys.argv[2]).resolve(); original = Path.stat
def device(path, *a, **kw):
    st = original(path, *a, **kw)
    if path == repo.parent:
        fields = list(st); fields[2] += 1; return os.stat_result(fields)
    return st
with patch.object(Path, 'stat', device):
    location = m.root(repo)
assert repo in location.parents, location
PYTEST
git check-ignore -q .megavibe-work/output
mkdir 'configured [space]'
INNER=$(MEGAVIBE_PROJECT_VOLUME="$PWD/configured [space]" python3 "$REPO/scripts/project-storage.py" root .)
echo scratch > "$INNER/sweep.txt"
git check-ignore -q "$INNER/sweep.txt"
printf 'ok: project/configured/mount-root placement, review listing, registered and attached session footprint\n'

# Start the snapshot fixture without a prior periodic-report state.
rm -f "$MEGAVIBE_HOME/snapshot-state.json"
cat > "$T/bin/uname" <<'EOF'
#!/bin/sh
echo Darwin
EOF
cat > "$T/bin/tmutil" <<'EOF'
#!/bin/sh
[ "$1" = listlocalsnapshots ] || exit 9
printf 'Snapshots for volume group containing disk /:\ncom.apple.TimeMachine.2026-01-01-010101.local\n'
EOF
cat > "$T/bin/diskutil" <<'EOF'
#!/bin/sh
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>PurgeableSpace</key><integer>10737418240</integer></dict></plist>'
EOF
chmod +x "$T/bin/"*
python3 "$REPO/scripts/disk-snapshots.py" >"$T/out"
grep -q '1 local snapshot' "$T/out"; grep -q '10.0 GiB APFS purgeable' "$T/out"
grep -q 'sudo tmutil thinlocalsnapshots / 10000000000 4' "$T/out"
bash "$DW" hygiene >"$T/out"
grep -q 'Time Machine' "$T/out"; grep -q 'git incoming' "$T/out"
git remote set-url origin ../remote.git
mkdir subdirectory
(cd subdirectory && bash "$DW" hygiene) >"$T/subdir-report"
grep -q 'git incoming' "$T/subdir-report"
printf 'ok: snapshots and incoming diagnostics even at healthy free space and from subdirectories\n'
