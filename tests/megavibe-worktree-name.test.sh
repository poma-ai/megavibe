#!/bin/bash
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/megavibe-worktree-name.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/home"
cat > "$T/bin/git" <<'EOF'
#!/bin/bash
printf 'git-called\n' >> "$GIT_CALLS"
if [[ -n "${TEST_CHECKOUT:-}" ]]; then
  case "$*" in
    'rev-parse --git-dir') printf '.git\n'; exit 0 ;;
    'rev-parse --show-toplevel') printf '%s\n' "$TEST_CHECKOUT"; exit 0 ;;
  esac
fi
exit 1
EOF
chmod +x "$T/bin/git"
cp "$REPO/megavibe" "$T/home/megavibe"
export HOME="$T/home" CLAUDE_CONFIG_DIR="$T/config"
export GIT_CALLS="$T/git.calls" MEGAVIBE_HOME="$T/home" PATH="$T/bin:$PATH"

set +e
out=$(bash "$MEGAVIBE_HOME/megavibe" worktree --help 2>&1)
rc=$?
set -e
[ "$rc" = 2 ]
grep -q 'usage: megavibe worktree <name>' <<< "$out"
[ ! -s "$GIT_CALLS" ]

set +e
out=$(bash "$MEGAVIBE_HOME/megavibe" worktree '' 2>&1)
rc=$?
set -e
[ "$rc" = 2 ]
grep -q 'usage: megavibe worktree <name>' <<< "$out"
[ ! -s "$GIT_CALLS" ]

# A valid name passes the check and reaches git (the stub fails, so the command fails after it).
set +e
out=$(bash "$MEGAVIBE_HOME/megavibe" worktree valid-name 2>&1)
rc=$?
set -e
[ "$rc" != 2 ]
[ -s "$GIT_CALLS" ]
# `! cmd` never trips set -e, so test it explicitly.
if grep -q 'usage: megavibe worktree <name>' <<< "$out"; then echo 'valid name got the usage error' >&2; exit 1; fi

# Give find enough matching paths to fill the pipe after head reads one line.
export TEST_CHECKOUT="$T/project"
unset MEGAVIBE_PROJECT_VOLUME CLAUDE_PROJECT_DIR
deliverables="$T/project-review/megavibe-deliverables"
mkdir -p "$TEST_CHECKOUT" "$MEGAVIBE_HOME/scripts" "$deliverables"
cp "$REPO/scripts/project-storage.py" "$MEGAVIBE_HOME/scripts/"
printf -v padding '%0200d' 0
for ((i = 0; i < 8192; i++)); do
  : > "$deliverables/report-$i-$padding"
done

rc=0
out=$(cd "$TEST_CHECKOUT" && bash "$MEGAVIBE_HOME/megavibe" worktree remove review 2>&1) || rc=$?
if [[ "$rc" != 1 || "$out" != *"holds files git does not track"* ]]; then
  printf 'expected a deliverables refusal (exit 1), got exit %s and output: %s\n' "$rc" "$out" >&2
  exit 1
fi

if [[ "$EUID" == 0 ]]; then
  echo 'skip unreadable deliverables test (root can read the directory)'
else
  report="$deliverables/report-0-$padding"
  chmod 0300 "$deliverables"
  rc=0
  out=$(cd "$TEST_CHECKOUT" && bash "$MEGAVIBE_HOME/megavibe" worktree remove review 2>&1) || rc=$?
  chmod 0700 "$deliverables"
  if [[ "$rc" != 1 || "$out" != *"$deliverables could not be read." || "$out" == *$'\n'* ]]; then
    printf 'expected a one-line unreadable deliverables refusal (exit 1), got exit %s and output: %s\n' "$rc" "$out" >&2
    exit 1
  fi
  [[ -f "$report" ]] || false
fi

# An uncommitted ledger inside the worktree exists only there: refuse. Real git from here on.
PATH=${PATH#"$T/bin:"}
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE TEST_CHECKOUT
git init -q "$T/led/repo"
cd "$T/led/repo"
git config user.name Test; git config user.email test@example.invalid
printf 'skipped/\n' > .gitignore; git add .gitignore; git commit -qm Initial
wt="$T/led/repo-lg"
remove_wt() { rc=0; out=$(bash "$MEGAVIBE_HOME/megavibe" worktree remove lg 2>&1) || rc=$?; }
refused_for() {
  remove_wt
  if [[ "$rc" != 1 || "$out" != *"the ledger $1 has uncommitted"* || ! -f "$1/ledger.json" ]]; then
    printf 'expected a refusal naming %s, got exit %s and output: %s\n' "$1" "$rc" "$out" >&2
    exit 1
  fi
}
git worktree add -q -b wt/lg "$wt"
for dir in "$wt/ledger" "$wt/sub/dir/ledger" "$wt/skipped/ledger" "$wt/capital/Ledger"; do
  mkdir -p "$dir"; echo '{}' > "$dir/ledger.json"
  refused_for "$dir"
  mv "$dir" "$T/led/moved-$((n = ${n:-0} + 1))"
done
# A repository inside the worktree holds its own commits, which go with it; so does a linked ledger folder.
git init -q "$wt/embedded"; mkdir -p "$wt/embedded/ledger"; echo '{}' > "$wt/embedded/ledger/ledger.json"
refused_for "$wt/embedded/ledger"
mv "$wt/embedded" "$T/led/moved-embedded"
mkdir -p "$wt/store/items" "$wt/link"; echo '{}' > "$wt/store/items/ledger.json"; ln -s ../store/items "$wt/link/ledger"
refused_for "$wt/store/items"
mv "$wt/store" "$T/led/moved-store"; mv "$wt/link" "$T/led/moved-link"
# Committed, then changed: still refused. Committed and clean (its lock file aside), and a folder of that
# name that is no ledger: removed.
mkdir -p "$wt/ledger" "$wt/other/ledger"; echo '{}' > "$wt/ledger/ledger.json"; echo x > "$wt/other/ledger/note"
git -C "$wt" add ledger; git -C "$wt" commit -qm Ledger
echo '{"a":1}' > "$wt/ledger/ledger.json"
refused_for "$wt/ledger"
git -C "$wt" checkout -q ledger/ledger.json
: > "$wt/ledger/.lock"; : > "$wt/ledger/.DS_Store"
remove_wt
if [[ "$rc" != 0 || -e "$wt" ]]; then printf 'expected the removal, got exit %s and output: %s\n' "$rc" "$out" >&2; exit 1; fi
echo 'ok'
