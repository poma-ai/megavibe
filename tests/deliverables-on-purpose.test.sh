#!/bin/bash
# A repository that tracks megavibe-deliverables/ on purpose (tracked files and an explicit
# negation in an allow-list .gitignore) gets no appended ignore rule and no warning, from
# init.sh and from git-size-guard.py alike. Without the negation both still act as before.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/deliverables-on-purpose.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL="fixture$(printf '\100')example.invalid"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
mkdir -p "$HOME"
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
mkrepo() {
  rm -rf "$T/repo"; mkdir -p "$T/repo/megavibe-deliverables"; cd "$T/repo"; git init -q
  printf '%s\n' "$1" > .gitignore
  printf report > megavibe-deliverables/report.md
  git add .gitignore megavibe-deliverables/report.md; git -c commit.gpgsign=false commit -qm initial
}
allow='*
!.gitignore
!megavibe-deliverables/
!megavibe-deliverables/**'
for neg in 'megavibe-deliverables/' '/megavibe-deliverables' 'megavibe-deliverables'; do
  mkrepo "$(printf '*\n!.gitignore\n!%s\n!megavibe-deliverables/**' "$neg")"
  cp .gitignore "$T/before"
  python3 "$REPO/scripts/git-size-guard.py" ignore-deliverables . > "$T/out" 2>&1
  check "guard leaves an allow-list alone (!$neg)" 'cmp -s .gitignore "$T/before" && [ ! -s "$T/out" ]'
  for mode in worktree staged deliverables; do python3 "$REPO/scripts/git-size-guard.py" $mode . >> "$T/out" 2>&1 || true; done
  check "guard does not warn in commit modes (!$neg)" '! grep -q "already tracked" "$T/out"'
done
mkrepo "$allow"
cp .gitignore "$T/before"
bash "$REPO/init.sh" "$T/repo" > "$T/init.out" 2>&1
check 'init.sh appends no deliverables rule and does not warn' '! grep -qxE "/?megavibe-deliverables/?" .gitignore && ! grep -q "already tracked" "$T/init.out" && ! grep -q "added megavibe-deliverables" "$T/init.out"'
printf new > megavibe-deliverables/new.md
check 'a new deliverable stays visible to git' '[ -z "$(git check-ignore megavibe-deliverables/new.md)" ]'
bash "$REPO/init.sh" "$T/repo" > "$T/init.out" 2>&1
check 'second init.sh run is quiet too' '! grep -qE "added megavibe-deliverables|already tracked" "$T/init.out"'
# A large allow-list .gitignore with CRLF line ends (a pipeline into grep -q failed here under pipefail).
mkrepo "$allow"
{ printf '%s\r\n' '*' '!.gitignore' '!megavibe-deliverables/' '!megavibe-deliverables/**'; for i in $(seq 5000); do printf '# filler %s\r\n' "$i"; done; } > .gitignore
git add .gitignore; git -c commit.gpgsign=false commit -qm big
cp .gitignore "$T/before"
bash "$REPO/init.sh" "$T/repo" > "$T/init.out" 2>&1
check 'large CRLF allow-list: init.sh appends nothing and does not warn' '! grep -qE "added megavibe-deliverables|already tracked" "$T/init.out" && [ -z "$(git check-ignore megavibe-deliverables/x.md)" ]'
python3 "$REPO/scripts/git-size-guard.py" ignore-deliverables . > "$T/out" 2>&1
check 'large CRLF allow-list: guard leaves it alone' '[ ! -s "$T/out" ] && [ -z "$(git check-ignore megavibe-deliverables/x.md)" ]'
# Negation without tracked files, and tracked files without a negation: unchanged behaviour.
mkrepo 'node_modules/'
bash "$REPO/init.sh" "$T/repo" > "$T/init.out" 2>&1
check 'tracked without a negation still warns' 'grep -q "already tracked" "$T/init.out"'
rm -rf "$T/repo"; mkdir -p "$T/repo/megavibe-deliverables"; cd "$T/repo"; git init -q; printf '%s\n' "$allow" > .gitignore
python3 "$REPO/scripts/git-size-guard.py" ignore-deliverables . > "$T/out" 2>&1
check 'a negation with nothing tracked still gets the rule' 'tail -n 1 .gitignore | grep -qx "/megavibe-deliverables"'
# a repository already damaged by an earlier megavibe (a rule appended after the negation): named, not edited
mkrepo "$allow"
printf 'megavibe-deliverables\n' >> .gitignore; git add .gitignore; git -c commit.gpgsign=false commit -qm damaged
dl() { grep -cE '^!?/?megavibe-deliverables' .gitignore; }
n0=$(dl)
bash "$REPO/init.sh" "$T/repo" > "$T/init.out" 2>&1
check 'damaged repository: init.sh names the overriding line and adds no deliverables rule' 'grep -q "still ignored by .gitignore:" "$T/init.out" && [ "$(dl)" = "$n0" ]'
python3 "$REPO/scripts/git-size-guard.py" ignore-deliverables . > "$T/out" 2>&1
check 'damaged repository: the guard names it too and adds nothing' 'grep -q "still ignored by .gitignore:" "$T/out" && [ "$(dl)" = "$n0" ]'
# the guard tells a caller whether a repository keeps its deliverables on purpose (node status uses it)
mkrepo "$allow"
rc=0; python3 "$REPO/scripts/git-size-guard.py" on-purpose . >/dev/null 2>&1 || rc=$?
check 'on-purpose mode: 0 for a repository that keeps them on purpose' '[ "$rc" = 0 ]'
mkrepo 'node_modules/'
rc=0; python3 "$REPO/scripts/git-size-guard.py" on-purpose . >/dev/null 2>&1 || rc=$?
check 'on-purpose mode: 1 otherwise' '[ "$rc" = 1 ]'
# node status: no "not ignored" warning for a memory repository that keeps them on purpose
mkrepo "$allow"
FN=$(sed -n '/^deliverables_check()/,/^}/p' "$REPO/scripts/megavibe-node.sh")
NODEOUT=$(M="$T/repo" MH="$REPO" bash -c "say() { echo \"\$*\"; }; $FN
deliverables_check" 2>&1 || true)
check 'node status: no false "not ignored" warning for an on-purpose repository' '! printf "%s" "$NODEOUT" | grep -q "is not ignored"'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
