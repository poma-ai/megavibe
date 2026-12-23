#!/bin/bash
# /bin/bash tests/user-default.test.sh
# scripts/user-default.py: the watch on the user-level model/effort default and `megavibe default`.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/user-default.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
eq() { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2] want [$3]"; fi; }
H="$T/h"; mkdir -p "$H/.megavibe/scripts" "$H/.claude"
cp "$REPO/scripts/user-default.py" "$H/.megavibe/scripts/"
cp "$REPO/megavibe" "$H/.megavibe/megavibe"
F="$H/.claude/settings.json"
run() { (cd "$T" && env -u ANTHROPIC_MODEL -u ANTHROPIC_DEFAULT_MODEL -u CLAUDE_CODE_EFFORT_LEVEL -u MEGAVIBE_USER_SETTINGS \
  -u MEGAVIBE_DEFAULT_AUTOCLEAR -u MEGAVIBE_DEFAULT_WATCH -u CLAUDE_CONFIG_DIR HOME="$H" MEGAVIBE_HOME="$H/.megavibe" "$@" 2>&1); }
chk() { run python3 "$H/.megavibe/scripts/user-default.py" check; }
mv_() { run bash "$H/.megavibe/megavibe" default "$@"; }
val() { jq -c "$1" "$F"; }
nbak() { find "$H/.claude" -name 'settings.json.megavibe-backup-*' | wc -l | tr -d ' '; }

# No settings file and no key: quiet, every time.
eq "no file: quiet" "$(chk)" ""
eq "no file, again: quiet" "$(chk)" ""
printf '%s\n' '{"permissions":{"allow":["Read"]}}' > "$F"
eq "file without the keys: quiet" "$(chk)" ""

# A key set since the last launch: one line, once.
printf '%s\n' '{"permissions":{"allow":["Read"]},"model":"opus"}' > "$F"
out=$(chk)
case "$out" in *"model opus (was unset)"*"this session only"*"megavibe default clear"*) ok ;; *) bad "changed model warns: [$out]" ;; esac
eq "warning is one line" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "1"
eq "warned once, not twice" "$(chk)" ""
eq "the warning changed nothing" "$(val .model)" '"opus"'
eq "unchanged key: quiet" "$(chk)" ""

# A changed value and a per-model effort (what /effort writes today).
printf '%s\n' '{"model":"fable","modelSettings":{"claude-opus-5-5":{"effortLevel":"high","autoCompactWindow":400000}}}' > "$F"
out=$(chk)
case "$out" in *"model fable (was opus)"*"effort for claude-opus-5-5 high (was unset)"*) ok ;; *) bad "change and per-model effort: [$out]" ;; esac
# A removed key is not a warning.
printf '%s\n' '{"modelSettings":{"claude-opus-5-5":{"effortLevel":"high","autoCompactWindow":400000}}}' > "$F"
eq "removed key: quiet" "$(chk)" ""
printf '%s\n' '{"model":"fable","modelSettings":{"claude-opus-5-5":{"effortLevel":"high","autoCompactWindow":400000}}}' > "$F"
chk >/dev/null

# megavibe default shows the values and where they come from.
out=$(mv_)
case "$out" in *"model:       fable"*"effort for claude-opus-5-5: high"*"none"*) ok ;; *) bad "show: [$out]" ;; esac
out=$(run env ANTHROPIC_MODEL=sonnet bash "$H/.megavibe/megavibe" default)
case "$out" in *"ANTHROPIC_MODEL=sonnet (environment)"*) ok ;; *) bad "show lists an env pin: [$out]" ;; esac

# clear: backup beside the file, other keys kept, file mode kept, then the watch stays quiet.
chmod 600 "$F"; before=$(cat "$F")
out=$(mv_ clear model); eq "clear model exits 0" "$?" "0"
eq "model removed" "$(val 'has("model")')" "false"
eq "effort kept by clear model" "$(val '.modelSettings["claude-opus-5-5"].effortLevel')" '"high"'
eq "one backup" "$(nbak)" "1"
eq "backup holds the old file" "$(cat "$(find "$H/.claude" -name 'settings.json.megavibe-backup-*')")" "$before"
eq "mode kept" "$(stat -c %a "$F" 2>/dev/null || stat -f %Lp "$F")" "600"
mv_ clear effort >/dev/null
eq "effort removed, other modelSettings keys kept" "$(val .modelSettings)" '{"claude-opus-5-5":{"autoCompactWindow":400000}}'
eq "quiet after megavibe's own clear" "$(chk)" ""
out=$(mv_ clear); eq "nothing to clear: exit 0" "$?" "0"
case "$out" in *"Nothing to clear"*) ok ;; *) bad "nothing to clear: [$out]" ;; esac
eq "no backup when nothing changed" "$(nbak)" "2"
mv_ clear bogus >/dev/null; eq "unknown clear target is a usage error" "$?" "2"

# Invalid JSON: clear refuses and changes nothing; the watch stays quiet and keeps its state.
printf '%s' '{"model":"opus",' > "$F"
mv_ clear >/dev/null; eq "invalid JSON refused" "$?" "2"
eq "invalid file untouched" "$(cat "$F")" '{"model":"opus",'
eq "invalid JSON: watch quiet" "$(chk)" ""
printf '%s' '[1]' > "$F"
mv_ clear >/dev/null; eq "non-object JSON refused" "$?" "2"

# A symlinked settings file: written through to its target, the link stays a link.
mkdir -p "$T/dot"; printf '%s\n' '{"model":"opus","theme":"dark"}' > "$T/dot/settings.json"
rm -f "$F"; ln -s "$T/dot/settings.json" "$F"
out=$(chk)
case "$out" in *"model opus"*) ok ;; *) bad "symlink: change seen through the link: [$out]" ;; esac
mv_ clear >/dev/null; eq "clear through a symlink exits 0" "$?" "0"
[ -L "$F" ] && ok || bad "symlink replaced by a file"
eq "target rewritten" "$(jq -c . "$T/dot/settings.json")" '{"theme":"dark"}'
eq "backup beside the target" "$(find "$T/dot" -name 'settings.json.megavibe-backup-*' | wc -l | tr -d ' ')" "1"

# Opt-in auto-clear: removes only what changed, says so in one line, keeps a backup.
rm -f "$F"; printf '%s\n' '{"effortLevel":"low"}' > "$F"; chk >/dev/null
printf '%s\n' '{"effortLevel":"low","model":"fable"}' > "$F"
out=$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)
case "$out" in *"removed the changed Claude default (model fable)"*"backup"*) ok ;; *) bad "auto-clear says so: [$out]" ;; esac
eq "auto-clear removed the changed key only" "$(val .)" '{"effortLevel":"low"}'
eq "auto-clear: next launch quiet" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)" ""
printf '%s\n' '{"effortLevel":"low","model":"fable"}' > "$F"
eq "default is off: warns, does not remove" "$(chk | grep -c 'model fable')$(val .model)" '1"fable"'

# Hostile or odd content: control characters are not printed raw, a BOM is read, a lone surrogate does not crash clear.
printf '{"model":"x\\u001b[2Jy%s"}\n' "$(printf 'a%.0s' $(seq 1 300))" > "$F"
out=$(chk)
case "$out" in *$'\033'*) bad "escape printed raw" ;; *'\x1b'*) ok ;; *) bad "control char shown escaped: [$out]" ;; esac
[ "${#out}" -lt 900 ] && ok || bad "long value capped (${#out} chars)"
printf '\xef\xbb\xbf{"model":"opus","theme":"dark"}\n' > "$F"
mv_ clear >/dev/null; eq "BOM file cleared" "$?" "0"
eq "BOM file: theme kept" "$(val .)" '{"theme":"dark"}'
printf '%s\n' '{"model":"opus","note":"\ud800"}' > "$F"
out=$(mv_ clear); eq "lone surrogate: clear exits 0" "$?" "0"
eq "lone surrogate: model removed, note kept" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("model" in d, d.get("note") == "\ud800")' "$F")" "False True"

printf '%s\n' '{"model":"opus","x":NaN}' > "$F"
mv_ clear >/dev/null; eq "NaN (not JSON) refused" "$?" "2"
eq "NaN file untouched" "$(cat "$F")" '{"model":"opus","x":NaN}'
python3 -c 'print("["*100000 + "]"*100000)' > "$F"
out=$(mv_ 2>&1); eq "deep nesting: show refuses, exit 2" "$?" "2"
case "$out" in *Traceback*) bad "deep nesting: traceback" ;; *) ok ;; esac
rm -f "$F"; ln -s "$F" "$F"
out=$(mv_ 2>&1); eq "symlink loop: show refuses, exit 2" "$?" "2"
case "$out" in *Traceback*) bad "symlink loop: traceback" ;; *) ok ;; esac
rm -f "$F"; printf '%s\n' '{"model":"opus"}' > "$F"; chk >/dev/null
ino=$(ls -i "$H/.megavibe/state/user-default.json" | awk '{print $1}')
chk >/dev/null
eq "unchanged: state file not rewritten" "$(ls -i "$H/.megavibe/state/user-default.json" | awk '{print $1}')" "$ino"
# A project pin written with a BOM is listed.
mkdir -p "$T/.claude"; printf '\xef\xbb\xbf{"model":"haiku"}\n' > "$T/.claude/settings.json"
case "$(mv_)" in *"model=haiku ("*"/.claude/settings.json)"*) ok ;; *) bad "BOM project pin listed" ;; esac
rm -f "$T/.claude/settings.json"

# A selective clear leaves another unreported change pending.
printf '%s\n' '{"model":"sonnet","effortLevel":"low"}' > "$F"; chk >/dev/null
printf '%s\n' '{"model":"sonnet","effortLevel":"high"}' > "$F"
mv_ clear model >/dev/null
case "$(chk)" in *"effort high (was low)"*) ok ;; *) bad "clear model kept the effort change pending" ;; esac
# Clearing the last effort keeps the containers.
printf '%s\n' '{"modelSettings":{"m1":{"effortLevel":"high"}},"theme":"dark"}' > "$F"
mv_ clear effort >/dev/null
eq "containers kept" "$(val .)" '{"modelSettings":{"m1":{}},"theme":"dark"}'
# CLAUDE_CONFIG_DIR names the settings file Claude Code reads.
mkdir -p "$T/prof"; printf '%s\n' '{"model":"opus"}' > "$T/prof/settings.json"; printf '%s\n' '{"model":"haiku"}' > "$F"
run env CLAUDE_CONFIG_DIR="$T/prof" bash "$H/.megavibe/megavibe" default clear model >/dev/null
eq "CLAUDE_CONFIG_DIR: its file cleared" "$(jq -c . "$T/prof/settings.json")" '{}'
eq "CLAUDE_CONFIG_DIR: ~/.claude untouched" "$(val .model)" '"haiku"'
# A project env pin the router honours is listed.
mkdir -p "$T/.claude"; printf '%s\n' '{"env":{"ANTHROPIC_DEFAULT_MODEL":"sonnet"}}' > "$T/.claude/settings.json"
case "$(mv_)" in *"ANTHROPIC_DEFAULT_MODEL=sonnet"*) ok ;; *) bad "project ANTHROPIC_DEFAULT_MODEL pin listed" ;; esac
printf '%s\n' '{}' > "$T/.claude/settings.json"
# Auto-clear decides again on every attempt: a concurrent write back to the seen value is not removed.
printf '%s\n' '{"model":"sonnet"}' > "$F"
out=$(run python3 -I -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("ud", sys.argv[1]); ud = importlib.util.module_from_spec(spec); spec.loader.exec_module(ud)
seen = {"model": "opus", "effortLevel": None, "modelEffort": {}}
calls = []
def select(d):
    if not calls:
        open(ud.SETTINGS, "w").write(json.dumps({"model": "opus"}) + "\n")
    calls.append(1)
    return {c[0] for c in ud.changes(seen, ud.snapshot(d))}
print(ud.rewrite(select)[0], len(calls))' "$H/.megavibe/scripts/user-default.py")
eq "concurrent write back: nothing removed, decided twice" "$out" "[] 2"
eq "concurrent write back: file kept" "$(val .model)" '"opus"'

# An empty read (a writer caught mid-write) changes nothing: not the file, not the baseline.
printf '%s\n' '{"model":"opus","theme":"dark"}' > "$F"; chk >/dev/null
: > "$F"
eq "empty read: quiet" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)" ""
eq "empty read: file not written" "$(wc -c < "$F" | tr -d ' ')" "0"
printf '%s\n' '{"model":"opus","theme":"dark"}' > "$F"
eq "content back after an empty read: no warning, no auto-clear" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)" ""
eq "content back: unchanged value kept" "$(val .model)" '"opus"'
printf '%s' '{"model":"sonnet","theme":"da' > "$F"
mv_ clear >/dev/null; eq "partial read: clear refuses" "$?" "2"
eq "partial read: file untouched" "$(cat "$F")" '{"model":"sonnet","theme":"da'
# A BOM-only file and a briefly missing file are blank reads too; clear never takes its first baseline from one.
printf '\xef\xbb\xbf' > "$F"
eq "BOM-only read: quiet" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)" ""
mv "$F" "$T/aside.json"
eq "missing read: quiet" "$(chk)" ""
mv "$T/aside.json" "$F"; printf '%s\n' '{"model":"opus","theme":"dark"}' > "$F"
eq "content back after BOM-only and missing reads: no auto-clear" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)$(val .model)" '"opus"'
H2="$T/h2"; mkdir -p "$H2/.claude"; : > "$H2/.claude/settings.json"
(cd "$T" && env -u CLAUDE_CONFIG_DIR -u MEGAVIBE_USER_SETTINGS HOME="$H2" MEGAVIBE_HOME="$H2/.megavibe" python3 "$H/.megavibe/scripts/user-default.py" clear >/dev/null 2>&1)
eq "clear on an empty file with no baseline records none" "$([ -e "$H2/.megavibe/state/user-default.json" ] && jq -c '.files | length' "$H2/.megavibe/state/user-default.json" || echo 0)" "0"
# Auto-clear whose own read is partial (Invalid) keeps the old baseline: the restored value is not a change.
printf '%s\n' '{"model":"opus"}' > "$F"; chk >/dev/null
printf '%s\n' '{"model":"sonnet"}' > "$F"
run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ud", sys.argv[1]); ud = importlib.util.module_from_spec(spec); spec.loader.exec_module(ud)
def partial(select):
    raise ud.Invalid("settings.json is not valid JSON (truncated)")
ud.rewrite = partial
ud.cmd_check()' "$H/.megavibe/scripts/user-default.py" >/dev/null
printf '%s\n' '{"model":"opus"}' > "$F"
eq "partial read in auto-clear: restored value not removed" "$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check)$(val .model)" '"opus"'
# A concurrent writer that truncates and rewrites the file (as a plain write does) while clear and
# auto-clear run: every write megavibe makes comes from a complete read, so the file is always the
# writer's content or that content minus the removed key, never shorter, never empty, never partial.
printf '%s\n' '{"model":"opus","theme":"dark"}' > "$F"; chk >/dev/null
out=$(run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 -I -c '
import importlib.util, json, os, sys, threading, time
spec = importlib.util.spec_from_file_location("ud", sys.argv[1]); ud = importlib.util.module_from_spec(spec); spec.loader.exec_module(ud)
full = json.dumps({"model": "sonnet", "theme": "dark", "pad": "x" * 4000}, indent=2) + "\n"
ok = {full.encode(), (json.dumps({"theme": "dark", "pad": "x" * 4000}, indent=2) + "\n").encode()}
stop = False
def writer():
    while not stop:
        with open(ud.SETTINGS, "w") as f:      # truncate, then write in pieces
            f.write(full[:10]); f.flush(); time.sleep(0.0005); f.write(full[10:])
        time.sleep(0.0005)
t = threading.Thread(target=writer); t.start()
bad = 0
for i in range(300):
    try:
        ud.rewrite(lambda d: {"model"})
    except ud.Invalid:
        pass
    with open(ud.SETTINGS, "rb") as f:
        b = f.read()
    # a read here can itself catch the writer mid-write; only a complete file is judged
    if b.endswith(b"}\n") and b not in ok:
        bad += 1
stop = True; t.join()
with open(ud.SETTINGS, "rb") as f:
    final = f.read()
print(bad, final in ok)' "$H/.megavibe/scripts/user-default.py")
eq "concurrent truncate-and-rewrite: only writer content or writer content minus the key" "$out" "0 True"
find "$H/.claude" -name 'settings.json.megavibe-backup-*' -size 0 | grep -q . && bad "an empty backup was written" || ok

# Off switch.
printf '%s\n' '{"model":"haiku"}' > "$F"
eq "MEGAVIBE_DEFAULT_WATCH=0: quiet" "$(run env MEGAVIBE_DEFAULT_WATCH=0 python3 "$H/.megavibe/scripts/user-default.py" check)" ""

# Concurrent launches: one warning between them.
printf '%s\n' '{"model":"sonnet"}' > "$F"
for i in 1 2 3 4 5 6; do chk > "$T/c$i" & done; wait
eq "six concurrent checks warn once" "$(cat "$T"/c[1-6] | grep -c 'model sonnet')" "1"

# Auto-clear records what the file holds after it: a key removed meanwhile is unset in the baseline,
# so setting it again warns.
printf '%s\n' '{"model":"opus","effortLevel":"low"}' > "$F"; chk >/dev/null
printf '%s\n' '{"effortLevel":"high"}' > "$F"
run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 "$H/.megavibe/scripts/user-default.py" check >/dev/null
eq "auto-clear removed effort" "$(val .)" '{}'
printf '%s\n' '{"model":"opus"}' > "$F"
case "$(chk)" in *"model opus (was unset)"*) ok ;; *) bad "re-set after auto-clear warns" ;; esac
# A relative CLAUDE_CONFIG_DIR is keyed by its absolute path: two projects' profiles do not share a baseline.
mkdir -p "$T/p1/prof" "$T/p2/prof"
printf '%s\n' '{"model":"opus"}' > "$T/p1/prof/settings.json"; printf '%s\n' '{"model":"sonnet"}' > "$T/p2/prof/settings.json"
rel() { (cd "$T/$1" && env -u MEGAVIBE_USER_SETTINGS -u MEGAVIBE_DEFAULT_AUTOCLEAR HOME="$H" MEGAVIBE_HOME="$H/.megavibe" CLAUDE_CONFIG_DIR=prof python3 "$H/.megavibe/scripts/user-default.py" check 2>&1); }
rel p1 >/dev/null; rel p2 >/dev/null
eq "relative profiles: no false warning" "$(rel p1)$(rel p2)" ""
# A `..` after a symlink is walked as the kernel walks it, not collapsed.
mkdir -p "$T/real/child" "$T/real/profile" "$T/profile"; ln -s "$T/real/child" "$T/link"
printf '%s\n' '{"model":"opus"}' > "$T/real/profile/settings.json"; printf '%s\n' '{"model":"sonnet"}' > "$T/profile/settings.json"
run env CLAUDE_CONFIG_DIR="$T/link/../profile" bash "$H/.megavibe/megavibe" default clear model >/dev/null
eq "link/..: the file the kernel reaches is cleared" "$(jq -c . "$T/real/profile/settings.json")" '{}'
eq "link/..: the collapsed path is untouched" "$(jq -c . "$T/profile/settings.json")" '{"model":"sonnet"}'
# A retry that finds the changed key already removed records the removal: setting the old value again warns.
printf '%s\n' '{"model":"opus"}' > "$F"; chk >/dev/null
printf '%s\n' '{"model":"sonnet"}' > "$F"
run env MEGAVIBE_DEFAULT_AUTOCLEAR=1 python3 -I -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("ud", sys.argv[1]); ud = importlib.util.module_from_spec(spec); spec.loader.exec_module(ud)
real = ud.rewrite
def racing(select):
    open(ud.SETTINGS, "w").write("{}\n")
    return real(select)
ud.rewrite = racing
ud.cmd_check()' "$H/.megavibe/scripts/user-default.py" >/dev/null
printf '%s\n' '{"model":"opus"}' > "$F"
case "$(chk)" in *"model opus (was unset)"*) ok ;; *) bad "removal seen by an auto-clear retry is recorded" ;; esac

# The launcher's fast path: one jq call decides "unchanged" without python; everything else goes to
# the script, so the blank-read rule is the script's own. A python3 stub logs every start.
H3="$T/h3"; mkdir -p "$H3/.claude" "$H3/.megavibe/scripts" "$T/stub"
cp "$REPO/scripts/user-default.py" "$H3/.megavibe/scripts/"
REALPY=$(python3 -c "import sys; print(sys.executable)")  # the interpreter itself: a shim on PATH would call the stub again
printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$T/pylog" "$REALPY" > "$T/stub/python3"; chmod +x "$T/stub/python3"
fns=$(sed -n '/^user_settings_file()/p; /^user_default_check() {/,/^}/p' "$REPO/megavibe")
F3="$H3/.claude/settings.json"
lc() {  # one launch's check; prints its output, then the number of python starts
  : > "$T/pylog"
  local out; out=$(cd "$T" && env -u CLAUDE_CONFIG_DIR -u MEGAVIBE_USER_SETTINGS -u MEGAVIBE_DEFAULT_AUTOCLEAR -u MEGAVIBE_DEFAULT_WATCH \
    HOME="$H3" MEGAVIBE_HOME="$H3/.megavibe" PATH="$T/stub:$PATH" "$@" bash -c "$fns"$'\nuser_default_check' 2>&1)
  printf '%s|%s' "$out" "$(wc -l < "$T/pylog" | tr -d ' ')"
}
eq "fast: no settings file, no python" "$(lc)" "|0"
printf '%s\n' '{"model":"opus","modelSettings":{"m1":{"effortLevel":"high","autoCompactWindow":1},"m2":{"x":1},"m3":"s"},"theme":"dark"}' > "$F3"
eq "fast: first launch runs python, quiet" "$(lc)" "|1"
eq "fast: unchanged (per-model effort, odd entries) skips python" "$(lc)" "|0"
printf '%s\n' '{"theme":"light","model":"opus","modelSettings":{"m1":{"effortLevel":"high","autoCompactWindow":1},"m2":{"x":1},"m3":"s"}}' > "$F3"
eq "fast: other keys changed only, skips python" "$(lc)" "|0"
printf '%s\n' '{"model":"sonnet","modelSettings":{"m1":{"effortLevel":"high"}}}' > "$F3"
case "$(lc)" in *"model sonnet (was opus)"*"|1") ok ;; *) bad "fast: a change runs python and warns" ;; esac
eq "fast: after the warning, unchanged again skips python" "$(lc)" "|0"
for blankcase in empty ws bom partial array; do
  case $blankcase in
    empty) : > "$F3" ;; ws) printf '  \n' > "$F3" ;; bom) printf '\xef\xbb\xbf' > "$F3" ;;
    partial) printf '%s' '{"model":"haiku","modelSe' > "$F3" ;; array) printf '%s\n' '["model"]' > "$F3" ;;
  esac
  eq "fast: $blankcase read goes to the script, which stays quiet" "$(lc env MEGAVIBE_DEFAULT_AUTOCLEAR=1)" "|1"
  printf '%s\n' '{"model":"sonnet","modelSettings":{"m1":{"effortLevel":"high"}}}' > "$F3"
  eq "fast: content back after a $blankcase read: no change, no python, nothing removed" "$(lc env MEGAVIBE_DEFAULT_AUTOCLEAR=1)$(jq -c .model "$F3")" '|0"sonnet"'
done
printf '%s' '{"files":' > "$H3/.megavibe/state/user-default.json"
eq "fast: a damaged record goes to the script" "$(lc)" "|1"
eq "fast: the script re-recorded it, next launch skips python" "$(lc)" "|0"
eq "fast: MEGAVIBE_DEFAULT_WATCH=0 skips everything" "$(lc env MEGAVIBE_DEFAULT_WATCH=0)" "|0"
lc env CLAUDE_CONFIG_DIR="$H3/.claude/" >/dev/null
eq "fast: a trailing slash in CLAUDE_CONFIG_DIR keys alike in shell and script" "$(lc env CLAUDE_CONFIG_DIR="$H3/.claude/")" "|0"

# clear follows a symlink retargeted between resolving it and replacing: the file written is the one the link names.
mkdir -p "$T/sw"; printf '%s\n' '{"model":"opus","n":"a"}' > "$T/sw/a.json"; printf '%s\n' '{"model":"opus","n":"b"}' > "$T/sw/b.json"
ln -s "$T/sw/a.json" "$T/sw/link.json"
out=$(run env MEGAVIBE_USER_SETTINGS="$T/sw/link.json" python3 -I -c '
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ud", sys.argv[1]); ud = importlib.util.module_from_spec(spec); spec.loader.exec_module(ud)
orig, swapped = ud.read_settings, []
def swap_once(path=None):
    r = orig(path)
    if not swapped:
        swapped.append(1); tmp = sys.argv[2] + ".new"; os.symlink(sys.argv[3], tmp); os.replace(tmp, sys.argv[2])
    return r
ud.read_settings = swap_once
print(ud.rewrite(lambda d: {"model"})[0])' "$H/.megavibe/scripts/user-default.py" "$T/sw/link.json" "$T/sw/b.json")
eq "swap: the link's new target is cleared" "$(jq -c . "$T/sw/b.json")" '{"n":"b"}'
eq "swap: the old target is untouched" "$(jq -c . "$T/sw/a.json")" '{"model":"opus","n":"a"}'

# show names a pin in a subdirectory as one a launch from the repository root ignores.
mkdir -p "$T/repo/leaf/.claude"; git -C "$T/repo" init -q 2>/dev/null; printf '%s\n' '{"model":"haiku"}' > "$T/repo/leaf/.claude/settings.json"
out=$(cd "$T/repo/leaf" && env -u CLAUDE_CONFIG_DIR -u MEGAVIBE_USER_SETTINGS HOME="$H" MEGAVIBE_HOME="$H/.megavibe" python3 "$H/.megavibe/scripts/user-default.py" show 2>&1)
case "$out" in *"model=haiku"*"ignores it unless --no-normalize"*) ok ;; *) bad "show: subdirectory pin labelled" ;; esac

# The launcher runs the check before routing, on the fresh and the resumed path, and the router
# reads the same settings file.
a=$(grep -n '^user_default_check$' "$REPO/megavibe" | head -1 | cut -d: -f1)
b=$(grep -n '^compute_router_args "\$@"' "$REPO/megavibe" | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && ok || bad "launcher: check before compute_router_args ($a, $b)"
eq "launcher: check on both launch paths" "$(grep -c '^ *user_default_check$' "$REPO/megavibe")" "2"
r=$(grep -n '^ *user_default_check$' "$REPO/megavibe" | head -1 | cut -d: -f1)
c=$(grep -n 'launch_claude --dangerously-skip-permissions --remote-control' "$REPO/megavibe" | head -1 | cut -d: -f1)
[ -n "$r" ] && [ -n "$c" ] && [ "$r" -lt "$c" ] && ok || bad "launcher: resume path checks before launching ($r, $c)"
usf=$(sed -n '/^user_settings_file()/p' "$REPO/megavibe")
eq "launcher: user settings follow CLAUDE_CONFIG_DIR" "$(env -u MEGAVIBE_USER_SETTINGS CLAUDE_CONFIG_DIR=/x bash -c "$usf; user_settings_file")" "/x/settings.json"
eq "usage-route: user settings follow CLAUDE_CONFIG_DIR" "$(grep -c 'SETTINGS="${MEGAVIBE_USER_SETTINGS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json}"' "$REPO/scripts/usage-route.sh")" "1"

printf 'user-default: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
