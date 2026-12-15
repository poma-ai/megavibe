#!/bin/bash
# /bin/bash tests/phase.test.sh
# scripts/phase.sh and template/.claude/hooks/phase-state.sh: the phase file megavibe-observer reads.
set -u
export MEGAVIBE_PHASE=1
REPO=$(cd "$(dirname "$0")/.." && pwd)
S="$REPO/scripts/phase.sh"; H="$REPO/template/.claude/hooks/phase-state.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/phase-test.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
ph() { env -u CLAUDE_CODE_SESSION_ID MEGAVIBE_HOME="$T" bash "$S" "$@" 2>/dev/null; }
SID=11111111-2222-3333-4444-555555555555; F="$T/phase/$SID"
instr() { [ "$(wc -l < "$1" | tr -d " ")" = 1 ] && [ "$(wc -c < "$1" | tr -d " ")" -le 600 ] && grep -q "^Work phase (MEGAVIBE_PHASE=1" "$1" && grep -q "megavibe phase <phase>" "$1"; }
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }   # GNU first: its `stat -f` succeeds with file-system output, so a BSD-first order never falls back (see launch-record.test.sh)

ph build "$SID"
check "valid phase writes <epoch>TAB<phase>" '[[ $(cat "$F") =~ ^[0-9]+$'"'\t'"'build$ ]]'
check "file 600, dir 700" '[ "$(mode "$F")" = 600 ] && [ "$(mode "$T/phase")" = 700 ]'
ph review "$SID"
check "overwrite replaces the phase, one line, no temp left" '[ "$(cut -f2 "$F")" = review ] && [ "$(wc -l < "$F" | tr -d " ")" = 1 ] && [ "$(ls -A "$T/phase" | wc -l | tr -d " ")" = 1 ]'
for p in chat research spec build review done; do ph "$p" "$SID"; check "phase $p accepted" '[ "$(cut -f2 "$F")" = '"$p"' ]'; done
ph spec "$SID"
ph bogus "$SID"; rc=$?
check "invalid phase exits non-zero and keeps the file" '[ $rc -ne 0 ] && [ "$(cut -f2 "$F")" = spec ]'
ph build '../x'; rc=$?
check "invalid id (path) exits non-zero, writes nothing" '[ $rc -ne 0 ] && [ ! -e "$T/x" ] && [ ! -e "$T/phase/../x" ]'
ph build "$(printf 'a%.0s' $(seq 65))"; rc=$?
check "id over 64 chars rejected" '[ $rc -ne 0 ]'
ph build; rc=$?
check "no id and no env rejected" '[ $rc -ne 0 ]'
env CLAUDE_CODE_SESSION_ID=envsid-1 MEGAVIBE_HOME="$T" bash "$S" done
check "id defaults to CLAUDE_CODE_SESSION_ID" '[ "$(cut -f2 "$T/phase/envsid-1")" = done ]'
command -v jq >/dev/null && {
  # output goes to a file: command substitution would strip a trailing newline and hide a hook that prints one
  hook() { printf '%s' "$1" | env MEGAVIBE_HOME="$T" bash "$H" > "$T/hook.out" 2>&1; RC=$?; OUT=$([ -s "$T/hook.out" ] && echo output); }
  mkdir -p "$T/scripts" && cp "$S" "$T/scripts/phase.sh"
  ph done "$SID"; hook '{"hook_event_name":"SessionStart","source":"compact","session_id":"'$SID'"}'
  check "SessionStart compact keeps the phase, exits 0, prints only the instruction" '[ "$(cut -f2 "$F")" = done ] && [ "$RC" = 0 ] && instr "$T/hook.out"'
  hook '{"hook_event_name":"SessionStart","source":"startup","session_id":"'$SID'"}'
  check "SessionStart startup resets to chat, exits 0, prints only the instruction" '[ "$(cut -f2 "$F")" = chat ] && [ "$RC" = 0 ] && instr "$T/hook.out"'
  hook '{"hook_event_name":"SessionEnd","session_id":"'$SID'"}'
  check "SessionEnd removes the file, exits 0, prints nothing" '[ ! -e "$F" ] && [ "$RC" = 0 ] && [ -z "$OUT" ]'
  ph chat a; ph chat ab; hook '{"hook_event_name":"SessionEnd","session_id":"a\u001fb"}'
  check "control char in the id is rejected, not canonicalised to another session's file" '[ -e "$T/phase/a" ] && [ -e "$T/phase/ab" ]'
  hook '{"hook_event_name":"SessionEnd","session_id":"../../x"}'; check "hook ignores an invalid id (exit 0, silent)" '[ "$RC" = 0 ] && [ -z "$OUT" ]'
}
# init.sh registers the hook exactly once per event, and the generated commands do what the hook does
if command -v jq >/dev/null; then
  PR="$T/proj"; mkdir -p "$PR" "$T/home"
  env HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude" MEGAVIBE_INIT_SKIP_HEAL=1 bash "$REPO/init.sh" "$PR" </dev/null >/dev/null 2>&1
  env HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude" MEGAVIBE_INIT_SKIP_HEAL=1 bash "$REPO/init.sh" "$PR" </dev/null >/dev/null 2>&1
  for ev in SessionStart SessionEnd; do
    n=$(jq --arg e "$ev" '[.hooks[$e][].hooks[].command | select(contains("phase-state.sh"))] | length' "$PR/.claude/settings.json" 2>/dev/null)
    check "init.sh (run twice) registers phase-state.sh exactly once under $ev" '[ "$n" = 1 ]'
  done
  # the commands Claude Code would run for a given event and source/reason: selected by matcher, then executed
  cmds() { jq -r --arg ev "$1" --arg v "$2" '.hooks[$ev][] | select((.matcher // "") as $m | $m == "" or $m == "*" or ($v | test("^(" + $m + ")$"))) | .hooks[].command | select(contains("phase-state.sh"))' "$PR/.claude/settings.json" 2>/dev/null; }
  # FN = commands run, FRC = first non-zero exit status, FOUT = all output
  fire() { local c r; FN=0; FRC=0; FOUT=""; : > "$T/fire.out"; while IFS= read -r c; do [ -n "$c" ] || continue; FN=$((FN + 1)); printf '%s' "$2" | env MEGAVIBE_HOME="$T" bash -c "$c" >> "$T/fire.out" 2>&1; r=$?; [ "$r" = 0 ] || [ "$FRC" != 0 ] || FRC=$r; done <<< "$1"; [ -s "$T/fire.out" ] && FOUT=output; return 0; }
  QUIET='[ "$FN" -ge 1 ] && [ "$FRC" = 0 ] && [ -z "$FOUT" ]'
  SSOK='[ "$FN" -ge 1 ] && [ "$FRC" = 0 ] && instr "$T/fire.out"'
  for src in startup resume clear; do
    ph build "$SID"; fire "$(cmds SessionStart $src)" '{"hook_event_name":"SessionStart","source":"'$src'","session_id":"'$SID'"}'
    check "SessionStart $src: the installed command resets to chat, exits 0, prints only the instruction" '[ "$(cut -f2 "$F" 2>/dev/null)" = chat ] && eval "$SSOK"'
  done
  ph review "$SID"; fire "$(cmds SessionStart compact)" '{"hook_event_name":"SessionStart","source":"compact","session_id":"'$SID'"}'
  check "SessionStart compact: the installed command keeps the phase, exits 0, prints only the instruction" '[ "$(cut -f2 "$F" 2>/dev/null)" = review ] && eval "$SSOK"'
  for why in clear logout prompt_input_exit other; do
    ph build "$SID"; fire "$(cmds SessionEnd $why)" '{"hook_event_name":"SessionEnd","reason":"'$why'","session_id":"'$SID'"}'
    check "SessionEnd $why: the installed command removes the phase file, exits 0, prints nothing" '[ ! -e "$F" ] && eval "$QUIET"'
  done
fi
command -v jq >/dev/null && {
  mkdir -p "$T/phase"; : > "$T/phase/old-sid"; : > "$T/phase/new-sid"; touch -t 202001010000 "$T/phase/old-sid"
  hook '{"hook_event_name":"SessionStart","source":"startup","session_id":"'$SID'"}'
  check "SessionStart prunes phase files older than 7 days, keeps recent ones" '[ ! -e "$T/phase/old-sid" ] && [ -e "$T/phase/new-sid" ] && [ "$RC" = 0 ] && instr "$T/hook.out"'
}
# opt-in: unset or 0 means off, in the script and both hook events, and the instruction is not printed
for mode_ in unset 0; do
  if [ $mode_ = unset ]; then OFFENV='env -u MEGAVIBE_PHASE'; OFFSET=; else OFFENV='env MEGAVIBE_PHASE=0'; OFFSET=MEGAVIBE_PHASE=0; fi
  rm -rf "$T/off"
  env -u CLAUDE_CODE_SESSION_ID -u MEGAVIBE_PHASE ${OFFSET:-} MEGAVIBE_HOME="$T/off" bash "$S" build "$SID" >/dev/null 2>&1; rc=$?
  check "MEGAVIBE_PHASE $mode_: phase.sh exits 0 and writes nothing" '[ $rc = 0 ] && [ ! -e "$T/off" ]'
  command -v jq >/dev/null && {
    mkdir -p "$T/off/scripts" "$T/off/phase"; cp "$S" "$T/off/scripts/phase.sh"; echo keep > "$T/off/phase/$SID"
    printf '%s' '{"hook_event_name":"SessionEnd","session_id":"'$SID'"}' | $OFFENV MEGAVIBE_HOME="$T/off" bash "$H" > "$T/hook.out" 2>&1; rc=$?
    check "MEGAVIBE_PHASE $mode_: SessionEnd hook leaves the file, exit 0, silent" '[ $rc = 0 ] && [ -f "$T/off/phase/$SID" ] && [ ! -s "$T/hook.out" ]'
    for src in startup compact; do
      printf '%s' '{"hook_event_name":"SessionStart","source":"'$src'","session_id":"'$SID'"}' | $OFFENV MEGAVIBE_HOME="$T/off" bash "$H" > "$T/hook.out" 2>&1
      check "MEGAVIBE_PHASE $mode_: SessionStart $src does not write chat and prints nothing" '[ "$(cat "$T/off/phase/$SID")" = keep ] && [ ! -s "$T/hook.out" ]'
    done
  }
done
# a symlinked phase directory must not redirect writes or deletions onto the link target
mkdir -p "$T/lt" "$T/ln"; echo keep > "$T/lt/$SID"; chmod 755 "$T/lt"; ln -s "$T/lt" "$T/ln/phase"
env -u CLAUDE_CODE_SESSION_ID MEGAVIBE_HOME="$T/ln" bash "$S" build "$SID" >/dev/null 2>&1; rc=$?
check "phase.sh refuses a symlinked phase directory: exit 1, target file and mode untouched" '[ $rc = 1 ] && [ "$(cat "$T/lt/$SID")" = keep ] && [ "$(mode "$T/lt")" = 755 ]'
command -v jq >/dev/null && {
  printf '%s' '{"hook_event_name":"SessionEnd","session_id":"'$SID'"}' | env MEGAVIBE_HOME="$T/ln" bash "$H" > "$T/hook.out" 2>&1; rc=$?
  check "SessionEnd hook skips a symlinked phase directory: target file kept, exit 0, silent" '[ $rc = 0 ] && [ -f "$T/lt/$SID" ] && [ ! -s "$T/hook.out" ]'
}
# the launcher form the skills and protocol use must work with the runtime only at $MEGAVIBE_HOME
mkdir -p "$T/reloc/scripts" "$T/nohome"; cp "$S" "$T/reloc/scripts/phase.sh"
env -u CLAUDE_CODE_SESSION_ID HOME="$T/nohome" MEGAVIBE_HOME="$T/reloc" bash "$REPO/megavibe" phase build "$SID" >/dev/null 2>&1; rc=$?
check "megavibe phase works with the runtime only at MEGAVIBE_HOME (no ~/.megavibe)" '[ $rc = 0 ] && [ "$(cut -f2 "$T/reloc/phase/$SID")" = build ]'
printf '%s passed, %s failed\n' "$PASS" "$FAIL"; [ "$FAIL" = 0 ]
