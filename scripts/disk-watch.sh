#!/bin/bash
# Megavibe — disk admission, bounded diagnostics and scratch budgets; no network.
#
#   disk-watch.sh check         silent when space is fine; when LOW or CRITICAL, one
#                               status line plus the biggest places to look
#   disk-watch.sh watch [secs]  loop for Monitor (default 60 s, minimum 30): prints only
#                               when free space moves by STEP GB or the level changes
#   disk-watch.sh footprint     one bounded estimate of Megavibe usage on the boot volume
#   disk-watch.sh growth scan|report [hours]   what filled the disk: `scan` measures the usual growers
#                               (caches, VM disks, tool logs) once, `report` shows the free-space trend, the
#                               largest directories and growth between scans (the mid-session hook only records
#                               free space; `growth record` is rate limited, `--force` samples now)
#   disk-watch.sh top           the biggest places to look, sizes only
#   disk-watch.sh level         one word for a caller that keeps its own state: OK, LOW,
#                               CRITICAL, or UNKNOWN when df could not answer (one bounded df,
#                               no directory scan)
#   disk-watch.sh admit [dest]  gate Megavibe's managed allocations before writing
#
# Env: MEGAVIBE_SCRATCH_BUDGET_GB (2; the session's own scratch, 0 = off),
#      MEGAVIBE_DISK_WARN_GB (unset: the larger of 40 GB and 15 percent of the volume), MEGAVIBE_DISK_CRIT_GB (8), MEGAVIBE_DISK_STEP_GB (1),
#      MEGAVIBE_DISK_PATH (default $HOME — the volume whose free space is measured).
#      MEGAVIBE_ALLOW_CRITICAL_DISK=1 explicitly overrides measured critical space
#      for a managed allocation; unreadable readings and Trash limits still apply.
#      GB here is 1024^3 bytes, as `df -h` counts it.
#
# Admission refuses unsafe allocations. Hygiene can thin snapshots only with
# the user's settings opt-in; it never empties Trash. `top` only lists sizes.
set -u

# Whole numbers only, no leading zeros (bash reads 08 as bad octal), capped so the
# arithmetic below cannot overflow. Anything else falls back to the default.
_int() {
  case "${1:-}" in ''|*[!0-9]*) echo "$2"; return ;; esac
  local v="${1#"${1%%[!0]*}"}"; v="${v:-0}"
  [ "${#v}" -gt 6 ] && { echo "$2"; return; }
  echo "$v"
}
# Warn line: MEGAVIBE_DISK_WARN_GB when set (a fixed number of GB); otherwise the larger of 40 GB
# and 15 percent of the volume, so a big disk is warned early too (a 460 GB disk at 69 GB).
WARN_FIXED=$(_int "${MEGAVIBE_DISK_WARN_GB:-}" 0); [ "$WARN_FIXED" -ge 1 ] || WARN_FIXED=0
WARN=$WARN_FIXED; [ "$WARN" -ge 1 ] || WARN=40
CRIT=$(_int "${MEGAVIBE_DISK_CRIT_GB:-}" 8);  [ "$WARN_FIXED" -lt 1 ] || [ "$CRIT" -le "$WARN" ] || CRIT=$WARN   # without a fixed warn line, level() clamps per volume
STEP=$(_int "${MEGAVIBE_DISK_STEP_GB:-}" 1);  [ "$STEP" -ge 1 ] || STEP=1
P="${MEGAVIBE_DISK_PATH:-$HOME}"
KB_PER_GB=1048576
TAB=$(printf '\t')

# Run a command for at most N seconds where perl or timeout exists (a stalled mount must
# not hang a session start); unbounded otherwise.
bounded() {
  local n=$1; shift
  if command -v perl &>/dev/null; then perl -MPOSIX -e '
    $seconds = shift; $pid = fork; exit 125 unless defined $pid;
    if (!$pid) { POSIX::setpgid(0, 0); exec @ARGV or exit 127 }
    POSIX::setpgid($pid, $pid);
    # Nested hygiene/probe supervisors own separate groups. Forward TERM first
    # so each can cancel its children before the final KILL of this group.
    my $reap = sub { kill "TERM", -$pid; select(undef, undef, undef, 0.1); kill "KILL", -$pid };
    $SIG{ALRM} = sub { $reap->(); waitpid($pid, 0); exit 124 };
    $SIG{TERM} = sub { $reap->(); waitpid($pid, 0); exit 143 };
    alarm $seconds; waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$n" "$@"
  elif command -v timeout &>/dev/null; then timeout "$n" "$@"
  else "$@"; fi
}

# df -Pk row: "<fs, may contain spaces> <total> <used> <avail> <N%> <mount, may contain spaces>".
# Anchor on the N% field rather than counting columns from the left.
# Prints "<avail kB>\t<total kB>\t<mount>" for the path ($1, default $P).
df_row() { bounded 3 df -Pk "${1:-$P}" 2>/dev/null | awk 'NR==2 { for (i = 5; i <= NF; i++) if ($i ~ /^[0-9]+%$/ && $(i-1) ~ /^-?[0-9]+$/ && $(i-2) ~ /^[0-9]+$/ && $(i-3) ~ /^[0-9]+$/) { cap = i; break }
  if (cap) { m = ""; for (j = cap + 1; j <= NF; j++) m = m (j > cap + 1 ? " " : "") $j; print $(cap-1) "\t" $(cap-3) "\t" m } }'; }
row_avail() { printf '%s' "${1%%"$TAB"*}"; }
row_rest() { printf '%s' "${1#*"$TAB"}"; }
row_total() { local r; r=$(row_rest "$1"); printf '%s' "${r%%"$TAB"*}"; }
row_mount() { local r; r=$(row_rest "$1"); printf '%s' "${r#*"$TAB"}"; }
# Skip the second df on the ordinary home-and-default-scratch volume.
default_on_primary() {
  local ids
  case "$(uname -s)" in
    Darwin) ids=$(bounded 1 stat -L -f '%d' "$P" /private/tmp 2>/dev/null) || return 1 ;;
    *) ids=$(bounded 1 stat -L -c '%d' "$P" /tmp 2>/dev/null) || return 1 ;;
  esac
  [[ "$ids" = *$'\n'* && "${ids%%$'\n'*}" = "${ids#*$'\n'}" ]]
}
# The volume the session scratch lives on, when CLAUDE_CODE_TMPDIR / MEGAVIBE_DATA_DIR moved it off /tmp
# and onto a different volume than $P. Prints that df row, or nothing.
scratch_row() {
  local b r
  if [[ -n "$1" && -z "${CLAUDE_CODE_TMPDIR:-}" ]] && default_on_primary; then return 0; fi
  b=$(bounded 3 "$(dirname "$0")/scratch-root.sh" base 2>/dev/null) || return 0
  [ -n "$b" ] || return 0
  r=$(df_row "$b") || return 0; [ -n "$r" ] || return 0
  [ "$(row_mount "$r")" = "$(row_mount "$1")" ] && return 0
  printf '%s' "$r"
}
gb() { awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }
warn_kb_for() { # total kB -> the warn line in kB for that volume (exact: no rounding to whole GB)
  if [ "$WARN_FIXED" -ge 1 ]; then echo $((WARN_FIXED * KB_PER_GB)); return; fi
  local t=${1:-0} w; case "$t" in ''|*[!0-9]*) t=0 ;; esac
  w=$((t * 15 / 100)); [ "$w" -ge $((40 * KB_PER_GB)) ] || w=$((40 * KB_PER_GB)); echo "$w"
}
warn_gb_for() { gb "$(warn_kb_for "${1:-0}")"; }
crit_kb_for() { # total kB -> the critical line in kB for that volume (never above its warn line)
  local c=$((CRIT * KB_PER_GB)) w; w=$(warn_kb_for "${1:-0}"); [ "$c" -le "$w" ] || c=$w; echo "$c"
}
level() { # kb [previous level] [total kB]: leave a worse level only once clear of its threshold by STEP
  local kb=$1 prev=${2:-} warn crit step=$((STEP * KB_PER_GB))
  warn=$(warn_kb_for "${3:-0}"); crit=$(crit_kb_for "${3:-0}")
  if [ "$kb" -lt "$crit" ]; then echo CRITICAL
  elif [ "$prev" = CRITICAL ] && [ "$kb" -lt $((crit + step)) ]; then echo CRITICAL
  elif [ "$kb" -lt "$warn" ]; then echo LOW
  elif [ "$prev" = LOW ] && [ "$kb" -lt $((warn + step)) ]; then echo LOW
  else echo OK; fi
}

top() {
  local c out="" skipped=0 sz
  SECONDS=0   # total budget for the scan: a session start must not wait on a slow disk
  local tmpglob="/tmp/claude-*"; [ -L /tmp ] && tmpglob=""   # /tmp is a symlink to /private/tmp on macOS: count it once
  # A session temp root moved by CLAUDE_CODE_TMPDIR / MEGAVIBE_DATA_DIR is listed too.
  local movedbase=""; movedbase=$(bounded 3 "$(dirname "$0")/scratch-root.sh" base 2>/dev/null) || movedbase=""
  case "$movedbase" in /tmp|/private/tmp) movedbase="" ;; esac
  local -a moved=(); [ -n "$movedbase" ] && moved=("$movedbase"/claude-*)
  for c in "$HOME/.Trash" "$HOME/.local/share/Trash" /private/tmp/claude-* $tmpglob ${moved[@]+"${moved[@]}"} \
           "$PWD/.agent/ASSETS" "$PWD/.agent/LOGS" "$PWD/.worktrees" "$PWD/.venv" "$PWD/node_modules" \
           "$HOME/.megavibe/logs" "$HOME/.cache"; do
    [ -d "$c" ] || continue
    # Each du gets at most the budget that is left (3 s each, 5 s in all), so the
    # whole scan ends by the budget instead of starting a full du at 4.9 s.
    left=$((5 - SECONDS)); [ "$left" -gt 3 ] && left=3
    if [ "$left" -le 0 ]; then skipped=$((skipped + 1)); continue; fi
    sz=$(bounded "$left" du -sk "$c" 2>/dev/null | awk 'NR==1 && $1 ~ /^[0-9]+$/ { print $1 }')
    if [ -z "$sz" ]; then skipped=$((skipped + 1)); continue; fi
    out="$out$sz$TAB$c
"
  done
  printf '%s' "$out" | awk -F'\t' -v h="$HOME" 'NF == 2 && $1 >= 102400 {
      p = $2; if (h != "" && index(p, h) == 1) p = "~" substr(p, length(h) + 1)
      printf "%d\t%s\n", $1, p }' | sort -rn | head -6 | awk -F'\t' -v sk="$skipped" '
    BEGIN { print "Biggest places to look (sizes only, nothing was deleted):" }
    { printf "  %6.1f GB  %s\n", $1 / 1048576, $2 }
    END { if (NR == 0) print "  none over 100 MB in the usual places"
          if (sk > 0) printf "  (%d location(s) could not be sized in time)\n", sk }'
}

status_line() { # kb mount level [label] [total kB]
  printf '%s: %s GB free on %s — %s (warn < %s GB, critical < %s GB)\n' "${4:-disk}" "$(gb "$1")" "$2" "$3" "$(warn_gb_for "${5:-0}")" "$(gb "$(crit_kb_for "${5:-0}")")"
}
worse() { # two level words -> the worse
  local w
  for w in CRITICAL LOW OK; do
    if [ "$1" = "$w" ] || [ "$2" = "$w" ]; then echo "$w"; return; fi
  done
  echo "${1:-OK}"
}

# The session's own scratch: <session temp root>/<project slug>/<session id>/ under every root
# scratch-root.sh names (scratchpad, task output, anything the harness put there for this session).
# Budget in GB: MEGAVIBE_SCRATCH_BUDGET_GB (default 2; 0 switches the budget off).
BUDGET=$(_int "${MEGAVIBE_SCRATCH_BUDGET_GB:-}" 2)
scratch_dirs() {
  local sid=$1 roots r project d phys seen=$'\n' failed=0
  case "$sid" in ''|-*|*[!A-Za-z0-9-]*) return 4 ;; esac
  roots=$(bounded 4 "$(dirname "$0")/scratch-root.sh" roots) || return 4
  [ -n "$roots" ] || return 4
  while IFS= read -r r; do
    [ -e "$r" ] || { [ ! -L "$r" ] || failed=4; continue; }
    [ -d "$r" ] && [ -r "$r" ] && [ -x "$r" ] || { failed=4; continue; }
    for project in "$r"/*; do
      [ "${project##*/}" != t ] && [ -d "$project" ] && [ ! -L "$project" ] || continue
      [ -x "$project" ] || { failed=4; continue; }
      d=$project/$sid
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      phys=$(cd -P -- "$d" 2>/dev/null && pwd -P) || { failed=4; continue; }
      case "$phys" in *$'\n'*|*$'\t'*) failed=4; continue ;; esac
      case "$seen" in *$'\n'"$phys"$'\n'*) continue ;; esac
      seen="$seen$phys"$'\n'; printf '%s\n' "$phys"
    done
  done <<< "$roots"
  return "$failed"
}
# 0: complete; registry: only the registry is incomplete (emitted paths still
# passed identity checks); 1: discovery, ownership or sizing also failed.
SCR_UNKNOWN=0
scratch_kb() {
  local sid=$1 dirs extra own row d p total=0 k covered
  SCR_UNKNOWN=0
  case "$sid" in ''|-*|*[!A-Za-z0-9-]*) SCR_UNKNOWN=1; echo 0; return ;; esac
  dirs=$(scratch_dirs "$sid") || SCR_UNKNOWN=1
  if [ -f "$(dirname "$0")/project-storage.py" ]; then
    if ! extra=$(bounded 4 python3 "$(dirname "$0")/project-storage.py" paths "$sid"); then
      [ "$SCR_UNKNOWN" != 0 ] || SCR_UNKNOWN=registry
    fi
    dirs=$(printf '%s\n%s\n' "$dirs" "$extra" | sort -u)
  fi
  own=$(bounded 6 "$(dirname "$0")/scratch-own.sh" list "$sid") || SCR_UNKNOWN=1
  while IFS="$TAB" read -r k p; do
    [ -n "$k" ] || continue
    case "$k" in *[!0-9]*) SCR_UNKNOWN=1; continue ;; esac
    covered=0
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      case "$p" in "$d"/*) covered=1 ;; esac
    done <<< "$dirs"
    [ "$covered" = 0 ] && total=$((total + k))
  done <<< "$own"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    covered=0
    while IFS="$TAB" read -r k p; do
      [ -n "$p" ] || continue
      case "$d" in "$p"|"$p"/*) covered=1 ;; esac
    done <<< "$own"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      case "$d" in "$p"/*) covered=1 ;; esac
    done <<< "$dirs"
    [ "$covered" = 0 ] || continue
    row=$(bounded 5 du -sk "$d" 2>/dev/null) || { SCR_UNKNOWN=1; continue; }
    k=${row%%"$TAB"*}
    case "$k" in ''|*[!0-9]*) SCR_UNKNOWN=1; continue ;; esac
    [ "$row" = "$k$TAB$d" ] || { SCR_UNKNOWN=1; continue; }
    total=$((total + k))
  done <<< "$dirs"
  echo "$total"
}

scratch_other() {
  local rows dirs rc=0 kb age name
  dirs=$(scratch_dirs "$1") || rc=$?
  rows=$(CLAUDE_CODE_SESSION_ID="$1" MEGAVIBE_SCRATCH_SESSION_DIRS="$dirs" \
    bounded 5 "$(dirname "$0")/scratch-own.sh" other 3) || rc=$?
  printf 'other temp usage:'
  while IFS="$TAB" read -r kb age name; do
    [ -n "$kb" ] || continue
    printf ' %s (%s kB, %s min old);' "$name" "$kb" "$age"
  done <<< "$rows"
  if [ "$rc" != 0 ]; then printf ' measurement incomplete'
  elif [ -z "$rows" ]; then printf ' none'; fi
  printf '\n'
}

# Admission is independent of advisory opt-outs and checks the boot disk even
# when HOME or the destination is on another volume. Unknown disk readings refuse.
unmeasured_trash() {
  if [ "${MEGAVIBE_ALLOW_UNMEASURED_TRASH:-0}" = 1 ]; then
    echo "disk admission: Trash at $1 cannot be read; proceeding under the user's MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 override. Disk critical limits and known Trash caps still apply." >&2
    return 0
  fi
  echo "disk admission refused: Trash at $1 cannot be read (Trash size incomplete). Restore Trash access (on macOS, Full Disk Access for the terminal/app), or the user may set MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 in their settings to allow work while its size is unknown. Agents must not enable this override." >&2
  return 2
}

# Trash size for admission. Only measured facts refuse: a Trash that cannot be read at
# all (a fast, fixable configuration fault), or a known size over the cap. A `du` that
# does not finish in 3 seconds (a Trash of many small files) is not a fact: admission
# then uses what is known: the last complete background measurement (cache) or a partial
# result from this admission, whichever is larger. It starts a background measurement
# when the cache is missing or older than MEGAVIBE_TRASH_SIZE_FRESH_MIN (15) and prints
# one warning line. A Trash known to be slow is not timed again while its cache is fresh.
# What arrived since the last complete measurement is not counted until the next one.
TRASH_STATE="${MEGAVIBE_TRASH_LEDGER_DIR:-$HOME/.megavibe/trash}"
TRASH_FRESH=$(( $(_int "${MEGAVIBE_TRASH_SIZE_FRESH_MIN:-}" 15) * 60 ))
TRASH_MEASURE_MAX=$(_int "${MEGAVIBE_TRASH_MEASURE_SECS:-}" 1800); [ "$TRASH_MEASURE_MAX" -ge 10 ] || TRASH_MEASURE_MAX=1800
trash_cache() { printf '%s/size-%s' "$TRASH_STATE" "$(printf '%s' "$1" | cksum | awk '{ print $1 }')"; }
# The cache holds one line: "<kB> <epoch measurement began> <seconds it took> <path>".
# Only the background worker writes it, one run at a time under its lock: a single
# writer, so no two measurements ever race for it. A fast measurement in an admission
# decides that admission only.
read_trash_cache() {
  local c line kb ts secs
  c=$(trash_cache "$1"); [ -f "$c" ] || return 1
  IFS= read -r line < "$c" 2>/dev/null || return 1
  read -r kb ts secs _ <<< "$line"
  case "$kb$ts$secs" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#kb}" -le 12 ] && [ "${#ts}" -le 12 ] && [ "${#secs}" -le 12 ] || return 1
  [ "${line#* * * }" = "$1" ] || return 1
  printf '%s %s %s\n' "$kb" "$ts" "$secs"
}
# One measurement per Trash at a time (mkdir lock; a lock older than the bound is stale).
trash_measure() {
  local path=$1 c lock start began row kb tmp
  c=$(trash_cache "$path"); lock="$c.lock"
  mkdir -p "$TRASH_STATE" 2>/dev/null || return 0
  if ! mkdir "$lock" 2>/dev/null; then
    [ -n "$(find "$lock" -maxdepth 0 -mmin +$(( TRASH_MEASURE_MAX / 60 + 2 )) 2>/dev/null)" ] || return 0
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  # The path is expanded now: a local variable is gone when the EXIT trap runs.
  trap "rmdir $(printf '%q' "$lock") 2>/dev/null" EXIT
  start=$SECONDS; began=$(date +%s)
  # Only a complete measurement is kept: a partial one (some entries unreadable) did not
  # see everything, so it cannot stand for the Trash. It counts as known for a day.
  row=$(bounded "$TRASH_MEASURE_MAX" du -sk "$path" 2>/dev/null) || return 0
  kb=${row%%"$TAB"*}
  case "$kb" in ''|*[!0-9]*) return 0 ;; esac
  tmp="$c.tmp.$$"
  printf '%s %s %s %s\n' "$kb" "$began" "$((SECONDS - start))" "$path" > "$tmp" && mv -f "$tmp" "$c"
}
# Bounded measurement worker: it ends by itself within TRASH_MEASURE_MAX and holds a lock,
# so admission never waits for it and never starts a second one.
start_trash_measure() {
  # Its own session, so a caller whose process group is killed on a timeout does not
  # take the measurement with it.
  if command -v perl >/dev/null 2>&1; then
    ( perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' bash "$0" trash-measure "$1" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  else
    ( bash "$0" trash-measure "$1" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  fi
}
admit_trash() { # path cap_kb -> 0 admit, 2 refuse
  local path=$1 capkb=$2 now cached ckb=0 cts=0 csecs=0 age=-1 row rc kb="" known basis why="" unreadable=0 cknown=0
  now=$(date +%s)
  if cached=$(read_trash_cache "$path"); then
    read -r ckb cts csecs <<< "$cached"; age=$((now - cts))
    # A measurement counts as known for a day; older history alone never refuses.
    [ "$age" -lt 0 ] || [ "$age" -gt 86400 ] || cknown=$ckb
  fi
  # Unreadable is a listing the system refused; a timeout (124) or a missing or
  # unrunnable tool (126, 127) says nothing about the Trash.
  bounded 3 ls -f "$path" >/dev/null 2>&1; rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 124 ] && [ "$rc" != 126 ] && [ "$rc" != 127 ]; then
    unmeasured_trash "$path" || return 2
    unreadable=1; why="the Trash cannot be read"   # the override admits an unknown size, never a known one over the cap
  elif [ "$age" -ge 0 ] && [ "$age" -lt "$TRASH_FRESH" ] && [ "$csecs" -ge 3 ]; then
    why="known to take longer than 3 seconds to measure"
  else
    row=$(bounded 3 du -sk "$path" 2>/dev/null); rc=$?
    kb=${row%%"$TAB"*}; case "$kb" in ''|*[!0-9]*) kb="" ;; esac
    if [ "$rc" = 0 ] && [ -n "$kb" ]; then
      if [ "$kb" -ge "$capkb" ]; then
        echo "disk admission refused: Trash exceeds $((capkb / KB_PER_GB)) GiB. Review with trash-review.py status; only the user may decide whether to empty it. Review marks alone do not reclaim space." >&2
        return 2
      fi
      return 0
    fi
    if [ "$rc" = 124 ]; then why="measuring did not finish in 3 seconds"; else why="measuring was incomplete (some entries unreadable)"; fi
  fi
  # A partial result in this admission is a lower bound for it only.
  known=$cknown; basis="last measurement"
  [ -n "$kb" ] && [ "$kb" -gt "$known" ] && { known=$kb; basis="partial measurement"; }
  [ "$unreadable" = 1 ] || { [ "$age" -ge 0 ] && [ "$age" -lt "$TRASH_FRESH" ]; } || start_trash_measure "$path"
  if [ "$known" -ge "$capkb" ]; then
    # A refusal from the cached measurement always starts a new one (one at a time, under
    # its lock), so a Trash emptied meanwhile is admitted as soon as that lands; the
    # message says how old the measurement it refuses on is.
    local when=""
    if [ "$basis" = "last measurement" ] && [ "$unreadable" = 1 ]; then
      when=", measured $((age / 60)) min ago; the Trash cannot be read now, so it is not measured again until access is restored"
    elif [ "$basis" = "last measurement" ]; then
      start_trash_measure "$path"
      when=", measured $((age / 60)) min ago; a new measurement has been started and work proceeds once it shows the Trash under the cap"
    fi
    echo "disk admission refused: Trash exceeds $((capkb / KB_PER_GB)) GiB (at least $(gb "$known") GiB by the $basis$when). Review with trash-review.py status; only the user may decide whether to empty it. Review marks alone do not reclaim space." >&2
    return 2
  fi
  [ "$unreadable" = 0 ] || return 0                # the override already printed its line
  local last="no measurement yet"
  [ "$age" -ge 0 ] && last="last measurement $(gb "$ckb") GiB, $((age / 60)) min ago"
  [ "$age" -lt 0 ] && [ "$cts" -gt 0 ] && last="the last measurement is dated in the future (clock change) and is ignored"
  echo "disk admission: Trash at $path not fully measured ($why); known at least $(gb "$known") GiB ($last); a background measurement keeps it current. Admitted: only a known size over the cap refuses." >&2
  return 0
}
admit() {
  local dest=${1:-$PWD} path row free cap trashkb
  while [ ! -e "$dest" ] && [ "$dest" != / ]; do dest=$(dirname "$dest"); done
  for path in / "$HOME" "$dest"; do
    row=$(df_row "$path")
    if [ -z "$row" ]; then echo "disk admission refused: cannot measure $path" >&2; return 2; fi
    free=$(row_avail "$row"); cap=$(crit_kb_for "$(row_total "$row")")
    if [ "$free" -lt "$cap" ]; then
      if [ "${MEGAVIBE_ALLOW_CRITICAL_DISK:-0}" = 1 ]; then
        echo "disk admission: CRITICAL on $path ($(gb "$free") GiB free); proceeding under MEGAVIBE_ALLOW_CRITICAL_DISK=1. Unreadable readings and Trash limits still apply." >&2
      else
        echo "disk admission refused: CRITICAL on $path ($(gb "$free") GiB free; need at least $(gb "$cap")). No new managed allocations. Inspect disk-watch.sh check; Trash moves and snapshot retention do not establish reclaimed space. To proceed explicitly, rerun this allocation with MEGAVIBE_ALLOW_CRITICAL_DISK=1." >&2
        return 2
      fi
    fi
  done
  cap=$(_int "${MEGAVIBE_TRASH_CAP_GB:-}" 20); [ "$cap" -gt 0 ] || cap=20
  for path in "$HOME/.Trash" "$HOME/.local/share/Trash"; do
    [ -d "$path" ] || continue
    admit_trash "$path" $((cap * KB_PER_GB)) || return 2
  done
}

hygiene() {
  bounded 30 bash "$0" hygiene-worker || printf '%s\n' 'disk hygiene: inspection incomplete; run disk-watch.sh hygiene again before assuming no retained data.'
}
confirmed_non_repository() {
  local dir
  [ "$2" = 128 ] || return 1
  case "$3" in
    'fatal: not a git repository (or any of the parent directories): .git'|\
    'fatal: not a git repository (or any parent up to mount point '*) ;;
    *) return 1 ;;
  esac
  # Even Git's ordinary non-repository message can mean unreadable metadata.
  # Check ancestors too: hygiene runs from project subdirectories as well.
  dir=$(cd -- "$1" 2>/dev/null && pwd -P) || return 1
  while :; do
    [ -r "$dir" ] && [ -x "$dir" ] || return 1
    [ ! -e "$dir/.git" ] && [ ! -L "$dir/.git" ] || return 1
    # Bare repositories have no .git entry. Their metadata can be unreadable too.
    if { [ -e "$dir/HEAD" ] || [ -L "$dir/HEAD" ]; } &&
       { [ -d "$dir/objects" ] || [ -L "$dir/objects" ]; } &&
       { [ -d "$dir/refs" ] || [ -L "$dir/refs" ]; }; then return 1; fi
    [ "$dir" != / ] || return 0
    dir=$(dirname "$dir")
  done
}
hygiene_worker() {
  local repo rc probe
  for repo in "$PWD" "${MEGAVIBE_HOME:-$HOME/.megavibe}/personal"; do
    [ -d "$repo" ] || continue
    if probe=$(LC_ALL=C bounded 2 git -C "$repo" rev-parse --git-dir 2>&1); then
      bounded 6 python3 "$(dirname "$0")/git-incoming.py" report "$repo" 2>&1 ||
        printf 'git incoming: inspection incomplete in %s (scan failed or timed out); run git-incoming.py report for this repository.\n' "$repo"
    else
      rc=$?
      if ! confirmed_non_repository "$repo" "$rc" "$probe"; then
        printf 'git incoming: inspection incomplete in %s (repository probe failed or timed out).\n' "$repo"
      fi
    fi
    [ "$repo" != "$PWD" ] || continue
  done
  bounded 26 python3 "$(dirname "$0")/disk-snapshots.py" --periodic 2>&1 ||
    printf '%s\n' 'disk snapshots: inspection incomplete (scan failed or timed out).'
}

case "${1:-check}" in
  admit) admit "${2:-$PWD}"; exit $? ;;
  trash-measure) [ -n "${2:-}" ] && [ -d "$2" ] && trash_measure "$2"; exit 0 ;;
  hygiene) hygiene ;;
  hygiene-worker) hygiene_worker ;;
  check)
    [ "${2:-}" = --space-only ] || hygiene
    row=$(df_row); srow=$(scratch_row "$row"); slvl=OK; lvl=OK; kb=0; mnt=""
    [ -n "$row" ] || [ -n "$srow" ] || exit 0
    if [ -n "$row" ]; then kb=$(row_avail "$row"); mnt=$(row_mount "$row"); lvl=$(level "$kb" "" "$(row_total "$row")"); fi
    [ -n "$srow" ] && slvl=$(level "$(row_avail "$srow")" "" "$(row_total "$srow")")
    [ "$lvl" = OK ] && [ "$slvl" = OK ] && exit 0
    if [ "$lvl" != OK ]; then status_line "$kb" "$mnt" "$lvl" disk "$(row_total "$row")"; fi
    if [ -n "$srow" ] && [ "$slvl" != OK ]; then
      status_line "$(row_avail "$srow")" "$(row_mount "$srow")" "$slvl" "scratch disk" "$(row_total "$srow")"
    elif [ -n "$srow" ]; then
      printf 'scratch disk: %s GB free on %s (session scratch is moved here; fine)\n' "$(gb "$(row_avail "$srow")")" "$(row_mount "$srow")"
    fi
    top
    ;;
  top) top ;;
  footprint)
    out=$(python3 "$(dirname "$0")/disk-footprint.py" 2>/dev/null) || out=""
    printf '%s\n' "${out:-megavibe: boot-volume footprint unknown (scratch unknown, temp unknown, worktrees unknown) — measurement incomplete}"
    ;;
  scratch) # [--kb] [session id]: exit 3 for a validated overage, 4 when incomplete without an enforceable overage
    withkb=0; [ "${2:-}" = "--kb" ] && { withkb=1; shift; }
    sid=${2:-${CLAUDE_CODE_SESSION_ID:-}}
    unknown=0
    if [ "$BUDGET" -lt 1 ]; then kb=0; else
      out=$(scratch_kb "$sid"; echo "unknown=$SCR_UNKNOWN"); kb=$(printf '%s' "$out" | head -1); unknown=${out##*unknown=}
    fi
    amount=$(gb "$kb"); [ "$unknown" = 0 ] || amount="at least $amount"
    line=$(printf "scratch: %s GB in this session's own folders (budget %s GB)" "$amount" "$BUDGET")
    case "$unknown" in
      registry) line="$line (measurement incomplete: storage registry)" ;;
      1) line="$line (measurement incomplete)" ;;
    esac
    if [ "$withkb" = 1 ]; then printf '%s\t%s\n' "$kb" "$line"
    else printf '%s\n' "$line"; scratch_other "$sid"; fi
    [ "$unknown" = 1 ] && exit 4
    # A damaged registry cannot erase an overage already established by
    # identity-checked paths and successful size/ownership checks. Its missing
    # entries can only add usage; a below-budget subtotal is still unknown.
    [ "$BUDGET" -ge 1 ] && [ "$kb" -gt $((BUDGET * KB_PER_GB)) ] && exit 3
    [ "$unknown" = registry ] && exit 4
    exit 0 ;;
  scratch-kb) scratch_kb "${2:-${CLAUDE_CODE_SESSION_ID:-}}"; [ "$SCR_UNKNOWN" = 0 ] || exit 4 ;;
  scratch-other) scratch_other "${2:-${CLAUDE_CODE_SESSION_ID:-}}" ;;
  level)
    row=$(df_row); srow=$(scratch_row "$row")
    [ -n "$row" ] || [ -n "$srow" ] || { echo UNKNOWN; exit 0; }
    lvl=""; [ -n "$row" ] && lvl=$(level "$(row_avail "$row")" "" "$(row_total "$row")")
    if [ -n "$srow" ]; then slvl=$(level "$(row_avail "$srow")" "" "$(row_total "$srow")"); if [ -n "$lvl" ]; then lvl=$(worse "$lvl" "$slvl"); else lvl=$slvl; fi; fi
    echo "$lvl"
    ;;
  watch)
    iv=$(_int "${2:-}" 60); [ "$iv" -ge 30 ] || iv=30
    last_kb=""; last_skb=""; last_lvl=""; last_plvl=""; last_slvl=""; fails=0
    while :; do
      row=$(df_row); srow=$(scratch_row "$row")
      if [ -z "$row" ] && [ -z "$srow" ]; then
        fails=$((fails + 1))
        [ "$fails" -ge 3 ] && { echo "disk: cannot read free space on $P, watch stopped"; exit 1; }
      else
        fails=0; lvl=""; kb=""; skb=""; delta=""; sx=""
        plvl=""; slvl=""
        if [ -n "$row" ]; then kb=$(row_avail "$row"); plvl=$(level "$kb" "$last_plvl" "$(row_total "$row")"); lvl=$plvl; fi
        if [ -n "$srow" ]; then   # the scratch volume counts too: each volume keeps its own hysteresis, the report shows the worse
          skb=$(row_avail "$srow"); slvl=$(level "$skb" "$last_slvl" "$(row_total "$srow")")
          if [ -n "$lvl" ]; then lvl=$(worse "$lvl" "$slvl"); else lvl=$slvl; fi
          sx=$(printf ', scratch disk %s GB free' "$(gb "$skb")")
        fi
        if [ -n "$kb" ] && [ -n "$last_kb" ]; then delta=$(awk -v a="$kb" -v b="$last_kb" 'BEGIN { printf " (%+.1f GB)", (a - b) / 1048576 }'); fi
        moved=0
        if { [ -z "$last_kb" ] && [ -z "$last_skb" ]; } || [ "$lvl" != "$last_lvl" ]; then moved=1
        else
          if [ -n "$kb" ] && [ -n "$last_kb" ]; then d=$((kb - last_kb)); [ "$d" -lt 0 ] && d=$((-d)); [ "$d" -ge $((STEP * KB_PER_GB)) ] && moved=1; fi
          if [ -n "$skb" ] && [ -n "$last_skb" ]; then d=$((skb - last_skb)); [ "$d" -lt 0 ] && d=$((-d)); [ "$d" -ge $((STEP * KB_PER_GB)) ] && moved=1; fi
        fi
        last_plvl=$plvl; last_slvl=$slvl   # every successful poll advances each volume's own hysteresis
        if [ "$moved" = 1 ]; then
          if [ -n "$kb" ]; then printf 'disk: %s GB free%s%s — %s\n' "$(gb "$kb")" "$delta" "$sx" "$lvl"
          else printf 'disk: primary volume unreadable%s — %s\n' "$sx" "$lvl"; fi
          [ "$lvl" != OK ] && [ "$lvl" != "$last_lvl" ] && top
          last_kb=$kb; last_skb=$skb; last_lvl=$lvl
        fi
      fi
      sleep "$iv"
    done
    ;;
  growth) # record [--force] | scan | report [hours] | paths: the growth log (disk-growth.py), read-only apart from its own log
    shift; exec python3 "$(dirname "$0")/disk-growth.py" "$@" ;;
  *) echo "usage: disk-watch.sh check | top | footprint | growth record|scan|report|paths | level | admit [destination] | scratch [session id] | watch [secs]" >&2; exit 2 ;;
esac
