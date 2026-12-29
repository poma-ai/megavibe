#!/bin/bash
# /bin/bash tests/amass-gate.test.sh
# amass-gate.sh: a reader round (codex-review.sh / claude-review.sh --as-reviewer) is refused
# (exit 6) without an amass run for THIS directory in the window; --no-amass "<reason>" covers
# only its own call and is recorded; other directories (same basename), old rows, dedupe rows
# and waivers do not count; one malformed row cannot hide or fake a sweep; an unwritable ledger
# fails the waiver; MEGAVIBE_AMASS_GATE=0 and a non-reviewer call are untouched. No model is
# called: the gate runs before the backend (a stub codex stands in).
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/amass-gate.XXXXXX") || exit 2
trap 'chmod -R u+w "$T" 2>/dev/null; rm -r "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
G="$REPO/scripts/amass-gate.sh"
export HOME="$T/home"; mkdir -p "$HOME"   # amass.sh registers its output directories under HOME
export AMASS_LEDGER="$T/ledger.jsonl"; unset MEGAVIBE_AMASS_GATE
P="$T/proj"; mkdir -p "$P"; cd "$P" || exit 2
P=$PWD
now() { date -u -v-"$1"M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-$1 min" +%Y-%m-%dT%H:%M:%SZ; }
row() { printf '{"ts":"%s","cmd":"%s","project":"%s","ok":1}\n' "$(now "$1")" "$2" "$3" >> "$AMASS_LEDGER"; }
reset() { rm -f "$AMASS_LEDGER"; }
rc_check() { "$G" check >/dev/null 2>&1; echo $?; }

[ "$(rc_check)" = 6 ] && ok || bad "no ledger blocks"
row 5 run other; [ "$(rc_check)" = 6 ] && ok || bad "another project's sweep does not count"
row 300 run proj; [ "$(rc_check)" = 6 ] && ok || bad "a sweep older than the window does not count"
row 5 dedupe proj; [ "$(rc_check)" = 6 ] && ok || bad "dedupe alone is not a sweep"
row 5 run proj; [ "$(rc_check)" = 0 ] && ok || bad "a recent run (old-format row, basename key) passes"
reset; "$G" waive "ab" >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "a waiver needs a real reason"
"$G" waive "hotfix: urgent" >/dev/null 2>&1; [ "$(rc_check)" = 6 ] && ok || bad "a waiver authorizes only its own call, never the window"
grep -q '"cmd":"waive"' "$AMASS_LEDGER" && ok || bad "the waiver is a ledger row"
reset; printf 'not json\n' > "$AMASS_LEDGER"; row 5 run proj; [ "$(rc_check)" = 0 ] && ok || bad "a malformed row does not hide a valid sweep"
reset; printf 'not json\n' > "$AMASS_LEDGER"; [ "$(rc_check)" = 6 ] && ok || bad "a ledger of only malformed rows blocks"
reset; printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"/elsewhere/proj"}\n' "$(now 5)" > "$AMASS_LEDGER"; [ "$(rc_check)" = 6 ] && ok || bad "same basename, other directory does not count"
reset; printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"%s","ok":1}\n' "$(now 5)" "$P" > "$AMASS_LEDGER"; [ "$(rc_check)" = 0 ] && ok || bad "a sweep from this directory counts"
chmod a-w "$AMASS_LEDGER"; "$G" waive "hotfix: cannot be written" >/dev/null 2>&1; [ $? -eq 0 ] && ok || bad "an unwritable ledger warns and proceeds (fail open)"; chmod u+w "$AMASS_LEDGER"
chmod 000 "$AMASS_LEDGER"; [ "$(rc_check)" = 0 ] && ok || bad "an existing unreadable ledger fails open"; chmod u+rw "$AMASS_LEDGER"
reset; printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"%s","ok":0,"calls":3}\n' "$(now 5)" "$P" > "$AMASS_LEDGER"; [ "$(rc_check)" = 6 ] && ok || bad "a sweep whose calls all failed does not count"
reset; printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"%s","ok":2,"calls":3}\n' "$(now 5)" "$P" > "$AMASS_LEDGER"; [ "$(rc_check)" = 0 ] && ok || bad "a sweep with a successful call counts"
reset; MEGAVIBE_AMASS_GATE=0 "$G" check; [ $? -eq 0 ] && ok || bad "gate off"
w=$("$G" waive "$(printf 'hotfix bad\033[31mreason')" 2>&1 >/dev/null); [[ "$w" != *$'\033'* ]] && ok || bad "control characters stripped from a waiver reason"
reset
# the review scripts: refused before any backend runs, waiver accepted for that call, non-reviewer untouched
mkdir -p "$T/bin"; printf '#!/bin/bash\necho "stub codex $*"; exit 0\n' > "$T/bin/codex"; chmod +x "$T/bin/codex"
# a fake claude for claude-review.sh: reports a claude.ai login, answers nothing else (no login or
# sandbox needed on the test machine); --tools none keeps the seatbelt out of these checks
cat > "$T/bin/fake-claude" <<'FAKE'
#!/bin/bash
case "$*" in *"auth status"*) echo '{"loggedIn":true,"authMethod":"claude.ai"}' ;; esac
exit 0
FAKE
chmod +x "$T/bin/fake-claude"
export CLAUDE_REVIEW_CLAUDE="$T/bin/fake-claude"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --prompt x 2>&1); rc=$?
[ $rc -eq 6 ] && [[ "$out" == *"no amass sweep recorded"* ]] && ok || bad "codex-review --as-reviewer refused (rc=$rc): $out"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --no-amass "hotfix, reviewed after the ship" --prompt x 2>&1); rc=$?
[ $rc -ne 6 ] && grep -q '"cmd":"waive"' "$AMASS_LEDGER" && ok || bad "codex-review --no-amass proceeds and records (rc=$rc): $out"
reset
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --prompt x 2>&1); rc=$?
[ $rc -ne 6 ] && ok || bad "a non-reviewer call is not gated (rc=$rc): $out"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --no-amass --prompt x 2>&1); rc=$?
[ $rc -eq 2 ] && ok || bad "--no-amass cannot swallow the next option (codex, rc=$rc)"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --no-amass 2>&1); rc=$?
[ $rc -eq 2 ] && ok || bad "--no-amass without a value (claude, rc=$rc)"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools none --prompt x 2>&1); rc=$?
[ $rc -eq 6 ] && ok || bad "claude-review --as-reviewer refused (rc=$rc): $out"
reset
# the gate comes after the scripts' own validation: usage errors keep their exit codes
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --prompt x --tools bogus 2>&1); rc=$?; [ $rc -eq 2 ] && ok || bad "claude --tools bogus keeps exit 2 (rc=$rc)"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --prompt x --max-input-kb oops 2>&1); rc=$?; [ $rc -eq 2 ] && ok || bad "claude --max-input-kb oops keeps exit 2 (rc=$rc)"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer 2>&1); rc=$?; [ $rc -eq 2 ] && ok || bad "codex without a prompt keeps exit 2 (rc=$rc)"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --prompt-file "$T/absent.md" 2>&1); rc=$?; [ $rc -eq 1 ] && ok || bad "codex with a missing prompt file keeps exit 1 (rc=$rc)"
# an oversized request keeps its own exit 2 (size is checked before the gate)
head -c 160000 /dev/zero | tr '\0' 'a' > "$T/large.txt"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools read --model haiku --prompt review "$T/large.txt" 2>&1); rc=$?
[ $rc -eq 2 ] && ok || bad "an oversized request keeps exit 2 (rc=$rc): $out"
# an inherited CDPATH must not make the gate look absent
out=$(CDPATH=. PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --prompt x 2>&1); rc=$?; [ $rc -eq 6 ] && ok || bad "CDPATH=. still gates codex-review (rc=$rc): $out"
out=$(CDPATH=. bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools none --prompt x 2>&1); rc=$?; [ $rc -eq 6 ] && ok || bad "CDPATH=. still gates claude-review (rc=$rc): $out"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools none --no-amass "hotfix: after the ship" --prompt x 2>&1); rc=$?
grep -q '"cmd":"waive"' "$AMASS_LEDGER" && ok || bad "claude-review --no-amass records its waiver (rc=$rc): $out"
reset; out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools none --no-amass "sweep ran earlier on the branch" --prompt x 2>&1); rc=$?
[ $rc -eq 2 ] && ! [ -s "$AMASS_LEDGER" ] && ok || bad "claude-review refuses a free-text waiver (rc=$rc): $out"
reset; out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --no-amass "re-review after fix round" --prompt x 2>&1); rc=$?
[ $rc -eq 2 ] && ok || bad "codex-review refuses a free-text waiver (rc=$rc): $out"
printf '# doc\n' > "$T/doc.md"
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --no-amass "prose: doc wording" --prompt x "$T/doc.md" 2>&1); rc=$?
[ $rc -ne 2 ] && [ $rc -ne 6 ] && ok || bad "codex-review passes its files to the prose check (rc=$rc): $out"

# --- waiver categories (2026-11-19): only oversize|prose|hotfix, the first two checked against the files
W="$T/w"; mkdir -p "$W"
wv() { "$G" waive "$@" >/dev/null 2>&1; echo $?; }
reset
[ "$(wv "sweep ran on the branch earlier")" = 2 ] && ok || bad "free-text waiver refused"
[ "$(wv "small diff, tested")" = 2 ] && ok || bad "small-diff waiver refused"
printf 'x=1\n' > "$W/a.py"; printf '# t\n' > "$W/a.md"; printf 'a,b\n' > "$W/d.csv"
[ "$(wv "oversize: big" "$W/a.py")" = 2 ] && ok || bad "oversize refused for a small file"
head -c 145000 /dev/zero | tr '\0' 'a' > "$W/big.py"; head -c 200000 /dev/zero | tr '\0' 'a' > "$W/big.csv"
[ "$(wv "oversize: big" "$W/big.py")" = 0 ] && ok || bad "oversize accepted over 150 KB"
[ "$(wv "Oversize" "$W/big.csv" "$W/a.py")" = 2 ] && ok || bad "data files do not make a review oversize"
[ "$(wv "prose: wording" "$W/a.md" "$W/d.csv")" = 0 ] && ok || bad "prose accepted for md+csv"
[ "$(wv "prose: wording" "$W/a.md" "$W/a.py")" = 2 ] && ok || bad "prose refused with a code file"
[ "$(wv "prose")" = 2 ] && ok || bad "prose refused without files"
printf 'diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-a\n+b\n' > "$W/p.patch"
[ "$(wv "prose: readme" "$W/p.patch")" = 0 ] && ok || bad "prose accepted for a patch of .md only"
printf 'diff --git a/x.sh b/x.sh\nnew file mode 100755\n--- /dev/null\n+++ b/x.sh\n@@ -0,0 +1 @@\n+echo x\n' >> "$W/p.patch"
[ "$(wv "prose: readme" "$W/p.patch")" = 2 ] && ok || bad "prose refused when the patch adds a script"
printf 'no paths here\n' > "$W/e.diff"; [ "$(wv "prose" "$W/e.diff")" = 2 ] && ok || bad "prose refused for a patch naming no paths"
printf 'diff --git a/run.py b/run2.py\nsimilarity index 100%%\nrename from run.py\nrename to run2.py\n' > "$W/ren.patch"
[ "$(wv "prose: x" "$W/ren.patch")" = 2 ] && ok || bad "prose refused for a patch that renames code (no ---/+++ lines)"
printf 'diff --git a/x.bin b/x.bin\nBinary files a/x.bin and b/x.bin differ\n' > "$W/bin.patch"
[ "$(wv "prose: x" "$W/bin.patch")" = 2 ] && ok || bad "prose refused for a binary non-data change"
printf 'diff --git a/i.png b/i.png\nBinary files a/i.png and b/i.png differ\n' > "$W/png.patch"
[ "$(wv "prose: x" "$W/png.patch")" = 0 ] && ok || bad "prose accepted for an image change"
printf 'diff --git "a/na\\303\\257ve.md" "b/na\\303\\257ve.md"\n--- "a/na\\303\\257ve.md"\n+++ "b/na\\303\\257ve.md"\n' > "$W/q.patch"
[ "$(wv "prose: x" "$W/q.patch")" = 0 ] && ok || bad "prose accepted for a quoted (escaped) prose path"
[ "$(wv "hotfix-ish")" = 2 ] && ok || bad "a category needs a delimiter (hotfix-ish refused)"
[ "$(wv "hotfix, after the ship")" = 0 ] && ok || bad "a comma after the category is a delimiter"
grep -q '"category":"oversize"' "$AMASS_LEDGER" && grep -q '"category":"prose"' "$AMASS_LEDGER" && ok || bad "categories recorded"

# --- status: silent without waivers, owed hotfix until a sweep runs in that directory
reset; [ -z "$("$G" status)" ] && ok || bad "status silent with no waivers"
"$G" waive "hotfix: prod down" >/dev/null 2>&1
st=$("$G" status); [[ "$st" == *"waivers (last 24 h): 1 (hotfix 1)"* && "$st" == *"sweeps owed: proj"* ]] && ok || bad "status shows the owed hotfix sweep: $st"
sleep 1; printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"%s","ok":1}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$P" >> "$AMASS_LEDGER"
st=$("$G" status); [[ "$st" != *"owed"* ]] && ok || bad "a later sweep settles the owed hotfix: $st"
# a sweep earlier in the ledger, in the same second, does not settle a later hotfix (ledger order breaks the tie)
reset; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '{"ts":"%s","cmd":"run","project":"proj","cwd":"%s","ok":1}\n{"ts":"%s","cmd":"waive","category":"hotfix","project":"proj","cwd":"%s","reason":"hotfix"}\n' "$ts" "$P" "$ts" "$P" > "$AMASS_LEDGER"
st=$("$G" status); [[ "$st" == *"sweeps owed: proj"* ]] && ok || bad "same-second earlier sweep leaves the hotfix owed: $st"

printf '{"ts":"%s","cmd":"waive","category":"hotfix","project":"gone","cwd":"/gone","reason":"hotfix"}\n' "$(now 14400)" >> "$AMASS_LEDGER"
st=$("$G" status); [[ "$st" != *"gone"* ]] && ok || bad "an owed hotfix older than 7 days is no longer listed: $st"
printf '{"ts":"%s","cmd":"waive","project":"old","cwd":"/x","reason":"free text"}\n' "$(now 5)" >> "$AMASS_LEDGER"
st=$("$G" status); [[ "$st" == *"unchecked 1"* ]] && ok || bad "a legacy free-text waiver shows as unchecked: $st"

# --- the sweep must be of THIS candidate in a git checkout
R="$T/repo"; mkdir -p "$R/.agent"; cd "$R" || exit 2; R=$PWD
git init -q; git config user.email t@t; git config user.name t; printf 'a\n' > f.sh; printf 'n\n' > .agent/n.md; git add -A; git commit -qm one
fprow() { printf '{"ts":"%s","cmd":"run","project":"repo","cwd":"%s","ok":1,"fingerprint":"%s"}\n' "$(now 1)" "$PWD" "$1" >> "$AMASS_LEDGER"; }
reset; fp=$("$G" fingerprint); [[ "$fp" == tree:* ]] && ok || bad "fingerprint in a git checkout: $fp"
fprow "$fp"; [ "$(rc_check)" = 0 ] && ok || bad "a sweep of this candidate counts"
printf 'n2\n' > .agent/n.md; [ "$(rc_check)" = 0 ] && ok || bad ".agent edits do not change the candidate"
printf 'b\n' > f.sh; out=$("$G" check 2>&1); rc=$?
[ $rc -eq 6 ] && [[ "$out" == *"other content"* ]] && ok || bad "a tracked edit after the sweep needs a new sweep (rc=$rc): $out"
git commit -qam two; [ "$(rc_check)" = 6 ] && ok || bad "a commit of unswept content needs a new sweep"
reset; fprow "$("$G" fingerprint)"; printf 'e\n' > f.sh; fprow "$("$G" fingerprint)"
git commit -qam swept; [ "$(rc_check)" = 0 ] && ok || bad "committing exactly the swept content keeps the sweep"
git commit -q --amend -m "swept, reworded"; [ "$(rc_check)" = 0 ] && ok || bad "amending the message keeps the sweep"
git -c diff.external=/bin/echo -c color.ui=always status >/dev/null; [ "$(GIT_EXTERNAL_DIFF=/bin/echo rc_check)" = 0 ] && ok || bad "diff settings do not change the fingerprint"
printf 'f\n' > f.sh; git add f.sh; [ "$(rc_check)" = 6 ] && ok || bad "a staged fix edit needs a new sweep"; git checkout -q HEAD -- f.sh
fprow "$("$G" fingerprint)"; [ "$(rc_check)" = 0 ] && ok || bad "a new sweep of the new commit counts"
# a nested project's .agent/ (cwd below the git top) is left out too
mkdir -p "$R/sub/.agent"; printf 'x\n' > "$R/sub/.agent/log.md"; printf 'c\n' > "$R/sub/c.py"; git add -A; git commit -qm three
cd "$R/sub" || exit 2; reset; fprow "$("$G" fingerprint)"
printf 'another note\n' > .agent/log.md; [ "$(rc_check)" = 0 ] && ok || bad "a nested .agent/ edit does not change the candidate"
printf 'd\n' > c.py; [ "$(rc_check)" = 6 ] && ok || bad "a nested code edit does change it"
git checkout -q -- c.py; cd "$R" || exit 2
# racy clean: an edit of the same size in the same second as the index write is still seen
reset; printf 'aaaa\n' > f.sh; git commit -qam racy; fprow "$("$G" fingerprint)"; printf 'bbbb\n' > f.sh; sleep 1
[ "$(rc_check)" = 6 ] && ok || bad "a same-second, same-size edit after the sweep needs a new sweep"
git checkout -q HEAD -- f.sh
reset; printf '{"ts":"%s","cmd":"run","project":"repo","cwd":"%s","ok":1}\n' "$(now 1)" "$R" >> "$AMASS_LEDGER"; [ "$(rc_check)" = 0 ] && ok || bad "a row without a fingerprint counts by the window"
cd "$P" || exit 2; [ -z "$("$G" fingerprint)" ] && ok || bad "no fingerprint outside git"

# --- the reader's FILES are compared with what the sweep read (real amass.sh runs, a fake model)
S="$T/stub"; mkdir -p "$S"
cat > "$S/claude" <<'FAKE'
#!/bin/bash
case "$*" in *"auth status"*) echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0 ;; esac
cat >/dev/null
[ -e "$(dirname "$0")/fail" ] && exit 1
if mv "$(dirname "$0")/fail-once" "$(dirname "$0")/failed-once" 2>/dev/null; then exit 1; fi
echo '[{"type":"result","is_error":false,"result":"F1 | P2 | a:1 | x | y","total_cost_usd":0.001}]'
FAKE
chmod +x "$S/claude"
SN=0; RN=0
sweep() { SN=$((SN+1)); AMASS_CLAUDE="$S/claude" AMASS_STAGGER=0 bash "$REPO/scripts/amass.sh" run --provider claude --out "$T/sweep.$SN" --no-lens --whole 1 "$@" >"$T/sweep.log" 2>&1; }
gate() { out=$("$G" check "$@" 2>&1); rc=$?; }
passes() { local m=$1; shift; gate "$@"; [ $rc -eq 0 ] && ok || bad "$m (rc=$rc): $out"; }
# refuses MESSAGE TEXT FILE...: TEXT (normally the file's name) must be in the refusal
refuses() { local m=$1 n=$2; shift 2; gate "$@"; [ $rc -eq 6 ] && [[ "$out" == *"$n: "* || "$out" == *"$n"*"other content"* ]] && ok || bad "$m (rc=$rc): $out"; }
# a repository with three tracked files, and $X, a directory outside it whose name starts like the repository's
newrepo() {
  RN=$((RN+1)); X="$T/r$RN-notes"; mkdir -p "$T/r$RN/src" "$X"; cd "$T/r$RN" || exit 2; reset
  git init -q; git config user.email t@t; git config user.name t
  printf 'a\n' > src/a.sh; printf 'l\n' > ledger.json; printf 'old\n' > src/old.sh; git add -A; git commit -qm one
}

# 1. a new file, swept while untracked, then committed unchanged
newrepo; printf 'new\n' > new.sh; sweep new.sh || bad "the fake sweep runs: $(cat "$T/sweep.log")"
passes "a swept untracked file passes" new.sh
git add new.sh; git commit -qm new; passes "a new file swept and then committed unchanged passes" new.sh
git diff HEAD~1 HEAD > "$X/c.patch"; passes "a patch of that commit passes" "$X/c.patch"
# 2. an untracked file edited after the sweep, or never given to it
newrepo; printf 'new\n' > new.sh; sweep new.sh; printf 'edited\n' > new.sh
refuses "an untracked file edited after the sweep is refused" new.sh new.sh
printf 'other\n' > other.sh; sweep src/a.sh; refuses "an untracked file no sweep was given is refused" other.sh src/a.sh other.sh
git diff --no-index /dev/null other.sh > "$X/o.patch"; refuses "a patch that names that file is refused" other.sh "$X/o.patch"
sweep src/a.sh --context other.sh; refuses "a --context file is not a swept file" other.sh other.sh
git add other.sh; sweep src/a.sh; passes "a file the sweep left out, staged before it, passes" src/a.sh other.sh
# 3. another tracked file changes between sweep and reader
newrepo; printf 'b\n' > src/a.sh; sweep src/a.sh; printf 'l2\n' > ledger.json
passes "an unrelated tracked edit does not refuse the round" src/a.sh src/old.sh
git commit -qam all; passes "nor does committing it" src/a.sh src/old.sh
git diff HEAD~1 HEAD -- src > "$X/s.patch"; passes "a patch of the swept change passes" "$X/s.patch"
git diff HEAD~1 HEAD > "$X/all.patch"; refuses "a patch that names an unswept file is refused" ledger.json "$X/all.patch"
gate; [ $rc -eq 6 ] && ok || bad "without files the tree rule stays (rc=$rc): $out"
printf 'c\n' > src/a.sh; refuses "an edit of the reviewed file is refused" src/a.sh src/a.sh
# an ordinary review of an unchanged candidate is never refused: files, patch, series, frozen copy; before and after the commit
newrepo; printf 'b\n' > src/a.sh; printf '# d\n' > "my doc.md"; printf 'n\n' > new.py; git rm -q src/old.sh; git mv ledger.json moved.json
mkdir .agent; printf 'n\n' > .agent/n.md; sweep src/a.sh "my doc.md" new.py
unchanged() {
  passes "$1: files" src/a.sh "$PWD/my doc.md" ./new.py moved.json; mkdir -p "$X/$1"; cp src/a.sh "my doc.md" new.py "$X/$1"
  passes "$1: frozen copy" "$X/$1/a.sh" "$X/$1/my doc.md" "$X/$1/new.py"
  git diff "$2" > in.patch; git diff -U0 "$2" > "$X/$1.diff"; passes "$1: new patches, in the repository and outside" in.patch "$X/$1.diff"
}
unchanged before HEAD; git add src "my doc.md" new.py .agent; git commit -qm work; unchanged after HEAD~1
git format-patch -q -o "$X/p" HEAD~1; passes "a format-patch file" "$X"/p/*.patch
diff -u .agent/n.md src/a.sh > "$X/plain.diff"; passes "a plain diff cannot be compared and passes" "$X/plain.diff"; [[ "$out" == *"not compared"*plain.diff* ]] && ok || bad "with a line: $out"
printf 'top\n' > a.sh; ( cd src && printf 'c\n' > a.sh && sweep a.sh; printf 'top2\n' > ../a.sh; git diff --relative -- a.sh > "$X/rel.patch"; "$G" check "$X/rel.patch" >/dev/null 2>&1 ) && ok || bad "a patch from a subdirectory whose name fits two files passes"
SN=$((SN+1))   # that sweep ran in a subshell
newrepo; printf 'src/*.sh text eol=lf\n' > .gitattributes; printf 'x\r\n' > src/w.sh; printf 'y\r\n' > src/v.sh; git add -A 2>/dev/null; sweep src/w.sh; cp src/w.sh "$X/w.sh"
passes "files git converts: swept, a frozen copy, and one only in the tree" src/w.sh "$X/w.sh" src/v.sh
# what the swept tree cannot say: a tracked file in a left-out directory, a file a patch stops tracking
newrepo; mkdir -p t/megavibe-deliverables; printf 's\n' > t/megavibe-deliverables/S.md; printf 'K=1\n' > local.env; git add -A; git commit -qm d
sweep src/a.sh; passes "a tracked file in a left-out directory" t/megavibe-deliverables/S.md; printf 'r\n' > t/megavibe-deliverables/r.md
refuses "an untracked one has to be swept" r.md t/megavibe-deliverables/r.md
printf 'K=2\n' > local.env; printf 'local.env\n' > .gitignore; git rm -q --cached local.env; git add .gitignore; sweep .gitignore; git diff --cached > "$X/u.patch"
passes "a patch that stops tracking a file does not ask for a sweep of the local copy" "$X/u.patch"; refuses "given as a file it is refused" local.env local.env
# several sweeps cover the files together; a sweep with failed calls
newrepo; printf '1\n' > n1.sh; printf '2\n' > n2.sh; sweep n1.sh; refuses "one of two files swept" n2.sh n1.sh n2.sh
sweep n2.sh; passes "two sweeps together cover both files" n1.sh n2.sh
printf '3\n' > n3.sh; touch "$S/fail"; sweep n3.sh; rm "$S/fail"; refuses "a sweep whose calls all failed covers nothing" n3.sh n3.sh
touch "$S/fail-once"; sweep n3.sh --whole 2; passes "one successful call read every file" n3.sh
[ -e "$S/failed-once" ] && ok || bad "a call of that sweep failed"
# paths: through a symlink, spaces and quotes
newrepo; Q="it's \"a\" b.sh"; mkdir "my dir"; printf 'q\n' > "my dir/$Q"; sweep "my dir/$Q"; ln -s "$PWD" "$X/link"
passes "absolute path" "$PWD/my dir/$Q"; passes "path through a symlink" "$X/link/my dir/$Q"
printf 'q2\n' > "my dir/$Q"; refuses "an edited file with spaces is named" "$Q" "$PWD/my dir/$Q"
# beside the reviewed files: data, .agent/, notes outside the repository
newrepo; printf 'n\n' > n.sh; sweep n.sh; mkdir .agent; for f in run.log .agent/t.md "$X/triage.md"; do printf 't\n' > "$f"; done
passes "data and notes beside a swept file" n.sh run.log .agent/t.md "$X/triage.md"
[[ "$out" == *triage.md* && "$out" == *run.log* ]] && ok || bad "they are named as not compared: $out"
printf 'x\n' > "$X/tool.sh"; refuses "an outside script no sweep saw is refused" tool.sh n.sh "$X/tool.sh"
printf 'z\n' > note.md; refuses "an untracked document in the repository is refused" note.md note.md
printf 'p\n' > "$X/plan.md"; sweep "$X/plan.md"; passes "a swept outside document passes" "$X/plan.md"
printf 'p2\n' > "$X/plan.md"; refuses "an outside document edited after its sweep is refused" plan.md "$X/plan.md"
# outside git, and before the first commit
mkdir -p "$T/nogit"; cd "$T/nogit" || exit 2; reset; printf 'a\n' > a.sh; sweep a.sh; passes "outside git a swept file passes" a.sh
printf 'b\n' > a.sh; refuses "outside git an edited file is refused" a.sh a.sh
mkdir -p "$T/fresh"; cd "$T/fresh" || exit 2; git init -q; git config user.email t@t; git config user.name t
reset; printf 'a\n' > a.sh; sweep a.sh; git add a.sh; git commit -qm one; passes "the first commit of a swept file passes" a.sh
printf 'z\n' > a.sh; git commit -qam two; refuses "an edit committed after it is refused" a.sh a.sh
# rows without file hashes keep the tree rule; a helper that fails leaves the gate open
newrepo; printf 'u\n' > u.sh
printf '{"ts":"%s","cmd":"run","cwd":"%s","ok":1,"fingerprint":"%s"}\n' "$(now 1)" "$PWD" "$("$G" fingerprint)" > "$AMASS_LEDGER"
passes "an older row without file hashes counts by the tree" u.sh
printf 'l2\n' > ledger.json; gate u.sh; [ $rc -eq 6 ] && [[ "$out" == *"other content"* ]] && ok || bad "and is refused by the tree (rc=$rc): $out"
newrepo; printf 'u\n' > u.sh; sweep u.sh; printf 'v\n' > v.sh; mkdir "$X/bin"
broken() { printf '#!/bin/bash\n%s\nexec "%s" "$@"\n' "$2" "$(command -v "$1")" > "$X/bin/$1"; chmod +x "$X/bin/$1"; out=$(PATH="$X/bin:$PATH" "$G" check "${3:-v.sh}" 2>&1); rc=$?; rm "$X/bin/$1"; [ $rc -eq 0 ] && [ -n "$out" ] && ok || bad "a failing $1 leaves the gate open (rc=$rc): $out"; }
refuses "with working helpers it is refused" v.sh v.sh
broken git 'exit 1'; broken git '[ "$1" = ls-tree ] && exit 1'; broken git 'case "$*" in *hash-object*) exit 1 ;; esac'; broken grep 'case "$*" in "-q -- ^"*) exit 2 ;; esac'
broken grep '[ "$1" = "-v" ] || [ $# != 1 ] || exit 2'; broken grep 'case "$1" in -qxF) exit 2 ;; esac'
for h in grep cut awk jq; do broken $h 'exit 2'; done
printf 'x\n' > src/a.sh; sweep src/a.sh; printf 'y\n' > src/a.sh; sweep v.sh; passes "edited after its own sweep, but in the tree of a later one" src/a.sh
broken git '[ "$1" = ls-tree ] && exit 1' src/a.sh; reset; sweep u.sh; printf 'v2\n' > v.sh
printf '{"ts":"%s","cmd":"run","cwd":"%s","ok":1,"fingerprint":7,"files":[3,{"sha":4}]}\n' "$(now 1)" "$PWD" >> "$AMASS_LEDGER"
refuses "a malformed row does not open the gate" v.sh v.sh
# both review scripts hand their files over
out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --prompt x v.sh 2>&1); rc=$?
[ $rc -eq 6 ] && [[ "$out" == *v.sh* ]] && ok || bad "codex-review passes its files (rc=$rc): $out"
out=$(bash "$REPO/scripts/claude-review.sh" --as-reviewer --tools none --prompt x v.sh 2>&1); rc=$?
[ $rc -eq 6 ] && [[ "$out" == *v.sh* ]] && ok || bad "claude-review passes its files (rc=$rc): $out"
sweep v.sh; out=$(PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --as-reviewer --prompt x "$PWD/v.sh" 2>&1); rc=$?
[ $rc -ne 6 ] && ok || bad "codex-review passes the gate after the sweep (rc=$rc): $out"
cd "$P" || exit 2
echo "amass-gate tests: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
