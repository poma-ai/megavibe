#!/bin/bash
# Upgrade an already tracked deliverable without changing its index or contents.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/git-deliverables-warning.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL="fixture$(printf '\100')example.invalid"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
mkdir -p "$HOME" "$T/repo/megavibe-deliverables"
cd "$T/repo"
git init -q
printf original > megavibe-deliverables/report.txt
git add -A; git -c commit.gpgsign=false commit -qm initial
SIZE="$REPO/scripts/git-size-guard.py"
check_warning() {
  grep -q 'WARNING: megavibe-deliverables/.*already tracked' "$T/output" || {
    printf 'FAIL: %s did not warn about tracked deliverables\n' "$1"; exit 1;
  }
  grep -q 'git rm -r --cached' "$T/output"
  git ls-files --error-unmatch megavibe-deliverables/report.txt >/dev/null
}
python3 "$SIZE" ignore-deliverables . > "$T/output" 2>&1
check_warning ignore-deliverables
cp .gitignore "$T/ignore"
python3 "$SIZE" ignore-deliverables . > "$T/output" 2>&1
check_warning ignore-deliverables-repeat
cmp .gitignore "$T/ignore"
printf edited > megavibe-deliverables/report.txt
python3 "$SIZE" worktree . > "$T/output" 2>&1
check_warning worktree
git add -A
staged=$(git write-tree)
python3 "$SIZE" staged . > "$T/output" 2>&1
check_warning staged
[ "$staged" = "$(git write-tree)" ]
[ "$(cat megavibe-deliverables/report.txt)" = edited ]
git diff --cached --name-only | grep -qx megavibe-deliverables/report.txt
# Only the user decides to stop tracking; the warning disappears afterwards.
git rm -qr --cached megavibe-deliverables
for mode in ignore-deliverables worktree staged; do
  python3 "$SIZE" "$mode" . > "$T/output" 2>&1
  [ ! -s "$T/output" ]
done
[ "$(cat megavibe-deliverables/report.txt)" = edited ]
printf 'PASS: tracked deliverables warn on ignore and both commit guards; index/content preserved; untracked output stays quiet\n'
