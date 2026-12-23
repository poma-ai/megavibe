#!/usr/bin/env bash
# Exercise the scanner against tracked content in an isolated repository.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/leak-scan-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
git init -q "$T"
cd "$T"
touch fixture.txt other.txt
git add fixture.txt other.txt
PASS=0
FAIL=0

check_scan() {
  local label="$1" expected="$2" content="$3" status=0 output
  printf '%s\n' "$content" > fixture.txt
  output=$(bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
  if [[ "$status" -eq "$expected" ]] &&
     { [[ "$expected" -eq 0 ]] ||
       { [[ "$output" == *'FAIL  personal identifiers in file content'* ]] &&
         [[ "$output" == *'fixture.txt:1:'* ]] &&
         [[ "$output" != *"$content"* ]]; }; }; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s (status %s, expected %s)\n' "$label" "$status" "$expected"
  fi
}

# Assemble synthetic addresses so the test source is not itself a finding.
host=forge.test
person="person@$host"
git_address="git@$host"
check_scan 'GitHub SSH probe' 0 'ssh -T git@github.com'
check_scan 'SCP-style clone' 0 'git clone git@github.com:org/repo.git'
check_scan 'SSH URL on another host' 0 "git clone ssh://$git_address/org/repo.git"
check_scan 'multiple generic accounts' 0 "$git_address $git_address"
check_scan 'personal address alone' 1 "$person"
check_scan 'personal SSH account' 1 "ssh -T $person"
check_scan 'personal address after generic account' 1 "$git_address $person"
check_scan 'personal address before generic account' 1 "$person $git_address"
for prefix in person person. person+ person- person_ person% 9; do
  check_scan 'longer local part ending in git' 1 "${prefix}$git_address"
done
home_path='/home/'
check_scan 'home path beside generic account' 1 "$git_address ${home_path}person/work"

# Removing the account must not join its neighbours into one of the whole-line exclusions.
check_scan 'gap around the account forms no exclusion (home shorthand)' 1 "~~$git_address/repo~~ contact $person"
check_scan 'gap around the account forms no exclusion (HOME)' 1 "\$${git_address}HOME contact $person"
for prefix in person! 9!; do
  check_scan 'local part with ! ending in git' 1 "${prefix}$git_address"
done

# A byte that is not UTF-8 must not make the filters drop lines, whatever the caller's locale.
utf=$(locale -a 2>/dev/null | grep -iE '^en_US\.utf-?8$' | head -1)
printf 'ssh -T %s caf\351\ncaf\351 %s\n%s\n' "$git_address" "$person" "$person" > fixture.txt
status=0; output=$(LC_ALL=${utf:-C.UTF-8} bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
if [[ "$status" -eq 1 && "$output" == *'fixture.txt:2:'* && "$output" == *'fixture.txt:3:'* ]]; then PASS=$((PASS + 1)); else
  FAIL=$((FAIL + 1)); printf 'FAIL: an address after a non-UTF-8 byte is reported (status %s)\n' "$status"; fi

# A zero byte that grep's binary check does not reach must not turn a filter's output into one notice.
{ printf '%40000s\n' x; printf '%s \000 end\n' "$person"; } > fixture.txt
printf '%s\n' "$person" > other.txt
status=0; output=$(bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
if [[ "$status" -eq 1 && "$output" == *'other.txt:1:'* && "$output" != *'leak-scan: clean'* ]]; then PASS=$((PASS + 1)); else
  FAIL=$((FAIL + 1)); printf 'FAIL: a late zero byte hides no finding (status %s)\n' "$status"; fi
: > other.txt

# A filter that fails must fail the scan, not empty its result.
mkdir -p "$T/stub"
for tool in sed grep; do
  real=$(command -v "$tool")
  { printf '#!/bin/bash\n'
    if [ "$tool" = sed ]; then printf 'case "$*" in *"git@["*) exit 4 ;; esac\n'
    else printf 'case "$*" in *"noreply|@"*) exit 2 ;; esac\n'; fi
    printf 'exec %q "$@"\n' "$real"; } > "$T/stub/$tool"
  chmod +x "$T/stub/$tool"
  printf '%s\n' "$person" > fixture.txt
  status=0; output=$(PATH="$T/stub:$PATH" bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
  if [[ "$status" -ne 0 && "$output" == *'a filter failed'* && "$output" != *'leak-scan: clean'* ]]; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: a failing %s filter fails the scan (status %s)\n' "$tool" "$status"; fi
  mv "$T/stub/$tool" "$T/stub/$tool.used"
done

# A file or a first grep that fails must not pass for "no match"; no match stays clean.
incomplete() {  # incomplete LABEL STUBDIR
  local status=0 output
  output=$(PATH="$2:$PATH" bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
  if [[ "$status" -ne 0 && "$output" == *'incomplete'* && "$output" != *'leak-scan: clean'* && "$output" != *"$person"* ]]; then
    PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s (status %s)\n' "$1" "$status"; fi
}
mkdir -p "$T/none" "$T/stub-first" "$T/stub-sed"
printf 'nothing\n' > fixture.txt
if [ "$(id -u)" != 0 ]; then
  chmod 000 fixture.txt
  incomplete 'an unreadable tracked file' "$T/none"
  chmod 644 fixture.txt
fi
{ printf '#!/bin/bash\ncase "$1" in -nIE*|-HnIE*) exit 2 ;; esac\n'; printf 'exec %q "$@"\n' "$(command -v grep)"; } > "$T/stub-first/grep"
{ printf '#!/bin/bash\ncase "$*" in *":0:"*) exit 4 ;; esac\n'; printf 'exec %q "$@"\n' "$(command -v sed)"; } > "$T/stub-sed/sed"
chmod +x "$T/stub-first/grep" "$T/stub-sed/sed"
incomplete 'a failing first grep' "$T/stub-first"
: > picture.png; git add picture.png
incomplete 'a failing sed in front of the binary check' "$T/stub-sed"
git update-index --force-remove picture.png
# A dangling link and a submodule entry have no content to read.
ln -s no-such-target link.txt; mkdir sub
git update-index --add --cacheinfo 160000,0000000000000000000000000000000000000001,absent-sub
git add link.txt; git update-index --add --cacheinfo 160000,0000000000000000000000000000000000000001,sub
status=0; output=$(bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
if [[ "$status" -eq 0 && "$output" == *'leak-scan: clean'* ]]; then PASS=$((PASS + 1)); else
  FAIL=$((FAIL + 1)); printf 'FAIL: a dangling link or a submodule is not an unreadable file (status %s)\n%s\n' "$status" "$output"; fi

# A shell option the caller exported does not turn "no match" into a failure.
status=0; output=$(env SHELLOPTS=errexit:pipefail bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
if [[ "$status" -eq 0 && "$output" == *'leak-scan: clean'* ]]; then PASS=$((PASS + 1)); else
  FAIL=$((FAIL + 1)); printf 'FAIL: an exported errexit keeps a clean scan clean (status %s)\n' "$status"; fi

# The file that cannot be read is named, and a file replaced by a folder is one.
printf 'x\n' > gone.txt; printf 'x\n' > turned.txt; git add gone.txt turned.txt
mv gone.txt "$T/gone.bak"; mv turned.txt "$T/turned.bak"; mkdir turned.txt
status=0; output=$(bash "$REPO/scripts/leak-scan.sh" --fast 2>&1) || status=$?
if [[ "$status" -ne 0 && "$output" == *'cannot read gone.txt'* && "$output" == *'cannot read turned.txt'* && "$output" != *'cannot read absent-sub'* ]]; then
  PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: unreadable files are named (status %s)\n%s\n' "$status" "$output"; fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
