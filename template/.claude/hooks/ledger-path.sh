#!/bin/bash
# Megavibe — the project's ledger, for the hooks that must know about one.
#
# Not a registered hook. log-tool-event.sh, compaction-autopilot.sh,
# on-session-start.sh, on-compact.sh, on-pre-compact.sh, compact-readiness.sh
# and the launcher source it.
#
# A ledger is an opt-in folder with one JSON file per item (README, "Ledger").
# scripts/ledger.py alone decides which one applies and what its items say.
# This runs on every tool call, so ledger_maybe first asks, with
# bash builtins only, whether there could be one: no process without a candidate.
# Without this file, ledger.py or python3 there is no ledger.
#
#   ledger_find          sets LEDGER_DIR (empty: no ledger); always returns 0.
#                        LEDGER_UNCHECKED=1: a candidate, but no answer.
#   ledger_newer FILE    was an item file (or what it links to) written after FILE?
#   ledger_is_item NAME  is NAME the file name of an item?
#   ledger_counts        (same folder as ledger_find) prints
#                        "OPEN IN-WORK WAITING DEFERRED"; status 1 when
#                        an item is unreadable or the count took too long.

LEDGER_DIR=""; LEDGER_UNCHECKED=""

ledger_find() {
  local rc=0
  LEDGER_DIR=""; LEDGER_UNCHECKED=""
  [ -f "${MEGAVIBE_HOME:-${HOME:-}/.megavibe}/scripts/ledger.py" ] || return 0
  ledger_maybe || return 0
  LEDGER_DIR=$(_ledger_py 2 where) || rc=$?
  if [ "$rc" -ne 0 ]; then LEDGER_DIR=""; fi
  if [ "$rc" -gt 1 ]; then LEDGER_UNCHECKED=1; fi
  return 0
}

# python3 may be a wrapper that starts children: they share one process group,
# which always ends with the call, and the output is a file, so that nobody waits
# for a child that keeps it open.
_ledger_py() { # _ledger_py SECONDS ARGUMENT...
  perl -e '
    my $secs = shift;
    open(my $out, "+>", undef) or exit 126;
    defined(my $pid = fork) or exit 126;
    # An alarm of its own: whoever ends the hook does not reach the new group.
    if (!$pid) { setpgrp(0, 0); alarm $secs + 1; open(STDOUT, ">&", $out) and exec @ARGV; exit 127 }
    $SIG{$_} = sub { kill "KILL", -$pid; exit 124 } for qw(ALRM TERM INT HUP);
    alarm $secs; waitpid($pid, 0); my $rc = $?;
    kill "KILL", -$pid;
    exit($rc >> 8 || 125) if $rc;
    seek($out, 0, 0); print <$out>;
  ' "$1" python3 -I "${MEGAVIBE_HOME:-${HOME:-}/.megavibe}/scripts/ledger.py" "${@:2}" 2>/dev/null </dev/null
}

# Any entry named `ledger` in reach? May say yes too often, never no where
# ledger.py finds one.
ledger_maybe() {
  local here="$PWD" dir="" rel="" sub text main
  case "${MEGAVIBE_LEDGER:-}" in 0) return 1 ;; /*) return 0 ;; esac
  if _ledger_above .; then return 0; fi
  # cd, not $(pwd -P): no process. The caller's PWD is put back.
  [ "$here" -ef . ] && cd -P . 2>/dev/null && dir="$PWD" && cd "$here" || return 0
  # In a linked git worktree the main checkout counts, from the same folder there upwards.
  while :; do
    if [ -f "$dir/.git" ]; then
      text=""; { IFS= read -r -d '' -n 65536 text < "$dir/.git"; } 2>/dev/null || true
      if [[ "$text" == "gitdir: "*/.git/worktrees/* ]]; then
        main="${text#gitdir: }"; main="${main%/.git/worktrees/*}"
        [[ "$text" == "gitdir: /"* ]] || main="$dir/$main"
        sub="$rel"
        while [ -n "$sub" ] && [ ! -d "$main$sub" ]; do sub="${sub%/*}"; done
        if _ledger_above "$main$sub"; then return 0; fi
      fi
    fi
    [ -n "$dir" ] || return 1
    rel="/${dir##*/}$rel"; dir="${dir%/*}"
  done
}

# FOLDER and the folders above it: 8 at most, none above $HOME. Every step adds
# /.. so that the system resolves links, not this code.
_ledger_above() {
  local dir="$1" level=0
  while [ "$level" -lt 8 ]; do
    if [ -e "$dir/ledger" ] || [ -L "$dir/ledger" ]; then return 0; fi
    if [ "$dir/" -ef / ] || [ "$dir/" -ef "${HOME:-/}" ]; then return 1; fi
    dir="$dir/.."; level=$((level + 1))
  done
  return 1
}

ledger_is_item() { [[ "$1" =~ ^[A-Za-z]?[0-9]{1,6}(\.[0-9]{1,6}){0,8}\.[Jj][Ss][Oo][Nn]$ ]]; }

ledger_newer() {
  local f
  if [ -z "$LEDGER_DIR" ] || [ ! -e "$1" ]; then return 1; fi
  while IFS= read -r -d '' f; do
    if ledger_is_item "${f##*/}"; then return 0; fi
  done < <(find -L "$LEDGER_DIR/" -maxdepth 1 -type f -newer "$1" -print0 2>/dev/null)
  return 1
}

ledger_counts() {
  local out
  [ -n "$LEDGER_DIR" ] && out=$(_ledger_py 5 -L "$LEDGER_DIR" counts) || return 1
  [[ "$out" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] || return 1
  printf '%s\n' "$out"
}
