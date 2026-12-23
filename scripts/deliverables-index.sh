#!/bin/bash
# deliverables-index.sh — keep a 1:1 phone copy of megavibe-deliverables/ honest.
#
# A session sends the folder's files to the user with SendUserFile (the user reads on a
# phone / Remote Control and cannot open laptop folders). This script is the bookkeeping:
# a ledger of what was sent, skipped or mirrored, and an INDEX.md that lists EVERY entry
# of the folder with its state, so nothing is silently missing.
#
#   deliverables-index.sh unsent                   entries not yet sent, skipped or mirrored (name order)
#   deliverables-index.sh mark NAME STATE...       record a state (sent YYYY-MM-DD | skipped: reason | URL), then rebuild INDEX.md
#   deliverables-index.sh index                    rebuild INDEX.md
#   deliverables-index.sh --dir DIR ...            folder (default ./megavibe-deliverables, or $MEGAVIBE_DELIVERABLES_DIR)
#
# Which project's folder (work about project B done from a session opened in project A):
#   deliverables-index.sh where NAME|PATH          print the megavibe-deliverables/ folder of the MOST SPECIFIC project:
#                                                  for PATH the nearest folder up (a repo inside an area wins over the
#                                                  area); for NAME (directory name, case ignored) the registered match
#                                                  lying inside every other match. An area-level result says so on
#                                                  stderr. Exit 1, nothing on stdout, for an unknown name, an equally
#                                                  specific tie, or a path outside any megavibe project
#   deliverables-index.sh projects                 list registered projects: name<TAB>root
#   deliverables-index.sh register [PATH]          record the project holding PATH (default .) in the registry
#   deliverables-index.sh check FILE               print a warning when FILE, inside one project's folder, names
#                                                  another registered project in its file name, its title, or
#                                                  (5+ times, with no mention of its own project) its text
#
# The registry is $MEGAVIBE_HOME/state/projects.list (default ~/.megavibe), one physical project root per line,
# appended by `register` (on-session-start.sh runs it in every project that has a megavibe-deliverables/ folder).
# A linked git worktree registers and resolves to its main checkout. A folder outside every project (a documents
# folder the user names) is never registered or guessed: record it as the canonical destination instead.
#
# Entries are the folder's top-level files and directories, minus STATUS.md, README.md,
# INDEX.md and dot files. The ledger is DIR/.mirror (one `name<TAB>state` line per call,
# the last line for a name wins). INDEX.md lines: `name | date | size | state`.
# Only the folder is ever written. Names with control characters are skipped with a note
# on stderr; a state is cut to one line of 200 printable characters.
set -euo pipefail

unset CDPATH   # a user CDPATH would make `cd -P relative/path` jump to another tree
REGISTRY="${MEGAVIBE_HOME:-${HOME:-}/.megavibe}/state/projects.list"

main_checkout() {  # physical main worktree of the git checkout rooted at $1 (first `git worktree list` entry), else empty
  local m
  m=$(git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p') || m=""
  [ -n "$m" ] && cd -P -- "$m" 2>/dev/null && pwd || true
}

project_root() {  # physical root of the most specific megavibe project holding $1: the nearest directory up that has
  local d main jumped=""   # a megavibe-deliverables/ folder; the root of a linked worktree counts as its main checkout
  if [ -d "$1" ]; then d=$(cd -P -- "$1" 2>/dev/null && pwd) || return 1
  else d=$(cd -P -- "$(dirname -- "$1")" 2>/dev/null && pwd) || return 1; fi
  while :; do
    if [ -z "$jumped" ] && [ -e "$d/.git" ]; then   # a checkout root (main, linked or nested repo): only a linked one maps elsewhere
      main=$(main_checkout "$d")
      if [ -n "$main" ] && ! [ "$main" -ef "$d" ]; then   # a linked worktree
        [ -d "$main/megavibe-deliverables" ] && { printf '%s\n' "$main"; return 0; }
        [ -d "$d/megavibe-deliverables" ] || { d=$main; jumped=1; continue; }   # at most one jump: no cycle   # folderless both: go on from the main checkout's place
      fi
    fi
    [ -d "$d/megavibe-deliverables" ] && { printf '%s\n' "$d"; return 0; }
    [ "$d" = / ] && return 1
    d=$(dirname -- "$d")
  done
}

inner_projects() {  # registered roots strictly inside $1, one per line
  registered | R="$1" awk -F'\t' 'index(tolower($2), tolower(ENVIRON["R"]) "/") == 1 { print $2 }'
}

area_note() {  # stderr note when $1 is an area: it holds other registered projects, none of which matched
  local inner
  inner=$(inner_projects "$1" | sed 's|.*/||' | LC_ALL=C sort -u | paste -sd, - | sed 's/,/, /g')
  [ -z "$inner" ] || echo "note: $1 is an area-level folder (registered projects inside it: $inner); no finer project matched" >&2
}

registered() {  # name<TAB>root for each registered root that still has a folder; one row per directory
  [ -f "$REGISTRY" ] || return 0     # (dedupe by device:inode, so ALPHA and alpha on a case-insensitive volume are one)
  local r id seen=" "
  awk '!seen[$0]++' "$REGISTRY" | while IFS= read -r r; do
    case "$r" in /*) ;; *) continue ;; esac
    case "$r" in *[[:cntrl:]]*) continue ;; esac
    [ -d "$r/megavibe-deliverables" ] || continue
    id=$(stat -c '%d:%i' "$r" 2>/dev/null || stat -f '%d:%i' "$r" 2>/dev/null || printf '%s' "$r")   # GNU first: its -f is filesystem status
    case "$seen" in *" $id "*) continue ;; esac
    seen="$seen$id "
    printf '%s\t%s\n' "${r##*/}" "$r"
  done
}

resolve_name() {  # roots registered under NAME (case ignored), narrowed to the one inside every other when there is
  local hits best   # one: one line = resolved, none = unknown, several = equally specific (a tie)
  hits=$(registered | W="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" awk -F'\t' 'tolower($1) == ENVIRON["W"] { print $2 }')
  [ -n "$hits" ] || return 0
  best=$(printf '%s\n' "$hits" | awk '{ r[NR] = $0 } END { for (i = 1; i <= NR; i++) { ok = 1
    for (j = 1; j <= NR; j++) if (j != i && index(tolower(r[i]), tolower(r[j]) "/") != 1) ok = 0   # case folded: APFS spellings
    if (ok) { print r[i]; exit } } }')
  printf '%s\n' "${best:-$hits}"
}

case "${1:-}" in
  where)
    [ $# -eq 2 ] && [ -n "$2" ] || { echo "usage: deliverables-index.sh where NAME|PATH" >&2; exit 2; }
    case "$2" in
      */*|.|..|~*)
        T="$2"; case "$T" in "~"|"~/"*) T="$HOME${T#\~}" ;; esac
        [ -e "$T" ] || { echo "error: no such path: $2" >&2; exit 1; }
        R=$(project_root "$T") || { echo "error: $2 is not inside a megavibe project (no megavibe-deliverables/ folder above it); a folder outside every project is the user's choice: record it as the canonical destination, do not create one" >&2; exit 1; }
        TD=$( [ -d "$T" ] && echo "$T" || dirname -- "$T")
        TOP=$(git -C "$TD" rev-parse --show-toplevel 2>/dev/null) && TOP=$(cd -P -- "$TOP" && pwd) || TOP=""
        MC=""; [ -z "$TOP" ] || MC=$(main_checkout "$TOP")
        ! [ "$MC" -ef "$R" ] || TOP=""   # a linked worktree resolved to its own main checkout is no fallback
        [ -z "$MC" ] || [ -z "$TOP" ] || TOP=$MC   # judge the checkout the walk actually followed
        case "$TOP" in "$R"/*) echo "note: the repository $TOP has no megavibe-deliverables/ folder; this is the folder of the area around it" >&2 ;; *) area_note "$R" ;; esac
        cd -P -- "$R/megavibe-deliverables" && pwd; exit 0 ;;
    esac
    HITS=$(resolve_name "$2")
    N=$(printf '%s' "$HITS" | grep -c . || true)
    if [ "$N" = 1 ]; then area_note "$HITS"; cd -P -- "$HITS/megavibe-deliverables" && pwd; exit 0; fi
    if [ "$N" = 0 ]; then
      echo "error: no registered project named $2 (a project registers when a megavibe session starts in it, or with: deliverables-index.sh register PATH). Registered:" >&2
      registered | cut -f1 | LC_ALL=C sort -u | sed 's/^/  /' >&2
    else
      echo "error: $N registered projects named $2 are equally specific (neither lies inside the other); pass the path instead:" >&2
      printf '%s\n' "$HITS" | sed 's/^/  /' >&2
    fi
    exit 1 ;;
  projects) registered; exit 0 ;;
  register)
    [ $# -le 2 ] || { echo "usage: deliverables-index.sh register [PATH]" >&2; exit 2; }
    R=$(project_root "${2:-.}") || { echo "error: ${2:-.} is not inside a megavibe project" >&2; exit 1; }
    case "$R" in *[[:cntrl:]]*) echo "error: a project path with control characters is not registered" >&2; exit 1 ;; esac
    mkdir -p "$(dirname -- "$REGISTRY")"
    [ ! -L "$REGISTRY" ] || { echo "error: $REGISTRY is a symlink: refusing to write through it" >&2; exit 1; }
    grep -Fxq -- "$R" "$REGISTRY" 2>/dev/null || printf '%s\n' "$R" >> "$REGISTRY"
    exit 0 ;;
  check)
    [ $# -eq 2 ] || { echo "usage: deliverables-index.sh check FILE" >&2; exit 2; }
    F="$2"
    FD=$(cd -P -- "$(dirname -- "$F")" 2>/dev/null && pwd) || exit 0
    case "$FD/" in */megavibe-deliverables/*) ;; *) exit 0 ;; esac
    case "$FD" in */megavibe-deliverables) OWNDIR=${FD%/megavibe-deliverables} ;; *) OWNDIR=${FD%%/megavibe-deliverables/*} ;; esac
    REL="${FD#"$OWNDIR"/megavibe-deliverables}/${F##*/}"
    if R=$(project_root "$OWNDIR"); then OWNDIR=$R; fi   # a worktree's own folder counts as its main checkout's
    OWN=$(printf '%s' "${OWNDIR##*/}" | tr '[:upper:]' '[:lower:]')
    OTHERS=$(registered | OD="$OWNDIR" awk -F'\t' '$2 != ENVIRON["OD"]')   # own-name rows stay: an area x may hold repo x
    [ -n "$OTHERS" ] || exit 0
    TEXT=""; [ -f "$F" ] && [ ! -L "$F" ] && TEXT=$(head -c 65536 -- "$F" 2>/dev/null | LC_ALL=C tr -d '\000' || true)
    printf '%s\n' "$TEXT" | OTHERS="$OTHERS" OWN="$OWN" REL="$REL" LC_ALL=C awk '
      function count(hay, w,   n, i, p, a, b) {   # whole-word occurrences of w in hay (both lower case)
        n = 0; p = 1
        if (w == "") return 0   # index(s, "") is 1 in awk: an empty needle would never advance
        while ((i = index(substr(hay, p), w)) > 0) {
          a = substr(hay, p + i - 2, 1); b = substr(hay, p + i - 1 + length(w), 1)
          if ((p + i - 1 == 1 || a !~ /[a-z0-9]/) && b !~ /[a-z0-9]/) n++
          p = p + i - 1 + length(w)
        }
        return n
      }
      { sub(/\r$/, ""); if (NR == 1) sub(/^\357\273\277/, "")   # CRLF files, a UTF-8 BOM
        body = body tolower($0) "\n"
        if (pend) { title = title " " tolower($0); pend = 0 }   # <title> text on the next line
        if (title == "" && ($0 ~ /^ ? ? ?#+[ \t]/ || tolower($0) ~ /<title[ \t>]|<h1/)) { title = tolower($0); if (tolower($0) ~ /<title[^>]*>[ \t]*$/) pend = 1 }
        if (NR == 1 && $0 ~ /^---[ \t]*$/) fm = 1
        else if (fm && $0 ~ /^(---|\.\.\.)[ \t]*$/) fm = 0
        else if (fm && title == "" && tolower($0) ~ /^title:/) title = tolower($0)   # YAML front matter
        if (title == "" && !fm && nb == 1 && $0 ~ /^=+[ \t]*$/) title = prev   # Setext: first text line over ===
        if ($0 !~ /^[ \t]*$/ && !fm && $0 !~ /^---/) { nb++; prev = tolower($0) } }
      END {
        name = tolower(ENVIRON["REL"]); own = ENVIRON["OWN"]
        k = split(ENVIRON["OTHERS"], rows, "\n")
        for (j = 1; j <= k; j++) {
          split(rows[j], f, "\t"); w = tolower(f[1]); if (w == "" || done[w]++) continue
          why = ""
          if (count(name, w)) why = "file name"
          else if (count(title, w)) why = "title"
          else if (length(w) >= 3 && count(body, w) >= 5 && count(body, own) == 0) why = "text"
          if (why != "") printf "%s\t%s\n", f[1], why
        }
      }' | while IFS="$(printf '\t')" read -r N WHY; do
        ROOTS=$(resolve_name "$N")   # the same answer `where` gives, never just the first registry row
        HERE=0; while IFS= read -r R; do [ -n "$R" ] && [ "$R" -ef "$OWNDIR" ] && HERE=1; done <<< "$ROOTS"
        [ "$HERE" = 0 ] || continue   # the name resolves to this very project (or ties with it): nothing to say
        QN=$(printf '%s' "$N" | sed "s/'/'\\\\''/g")
        if [ "$(printf '%s\n' "$ROOTS" | grep -c .)" = 1 ]; then
          printf 'megavibe-deliverables%s is in %s, but its %s names the registered project %s. If the work is about %s, it belongs in %s/megavibe-deliverables/ (deliverables-index.sh where '"'"'%s'"'"'), with at most a pointer here; if it belongs here, carry on.\n' "$REL" "${OWNDIR##*/}" "$WHY" "$N" "$N" "$ROOTS" "$QN"
        else
          printf 'megavibe-deliverables%s is in %s, but its %s names %s, and several equally specific registered projects have that name (%s). If the work is about one of them, move it to that project'"'"'s megavibe-deliverables/ (deliverables-index.sh where PATH), with at most a pointer here; if it belongs here, carry on.\n' "$REL" "${OWNDIR##*/}" "$WHY" "$N" "$(printf '%s\n' "$ROOTS" | paste -sd, - | sed 's/,/, /g')"
        fi
      done
    exit 0 ;;
esac

DIR="${MEGAVIBE_DELIVERABLES_DIR:-megavibe-deliverables}"
if [ "${1:-}" = "--dir" ]; then [ $# -ge 2 ] || { echo "error: --dir needs a value" >&2; exit 2; }; DIR="$2"; shift 2; fi
CMD="${1:-index}"; [ $# -gt 0 ] && shift
[ -d "$DIR" ] || { echo "error: no such folder: $DIR" >&2; exit 1; }
LEDGER="$DIR/.mirror"
[ ! -L "$LEDGER" ] || { echo "error: $LEDGER is a symlink: refusing to write through it" >&2; exit 1; }
[ ! -L "$DIR/INDEX.md" ] || rm -f "$DIR/INDEX.md"   # a link at INDEX.md is replaced, never followed
CR=$(printf '\r'); TAB=$(printf '\t')

entries() {   # sorted entry names, one per line
  local f n
  for f in "$DIR"/* ; do
    [ -e "$f" ] || continue
    [ ! -L "$f" ] || { echo "note: skipped a symlink: ${f##*/}" >&2; continue; }
    n=${f##*/}
    case "$n" in STATUS.md|README.md|INDEX.md) continue ;; esac
    case "$n" in *[[:cntrl:]]*) echo "note: skipped a name with control characters" >&2; continue ;; esac
    printf '%s\n' "$n"
  done | LC_ALL=C sort
}

state_of() {  # last ledger state for $1, else "unsent"
  local s=""
  if [ -f "$LEDGER" ]; then
    s=$(N="$1" awk -F'\t' '$1 == ENVIRON["N"] { s = $2 } END { print s }' "$LEDGER" 2>/dev/null || true)
  fi
  [ -n "$s" ] && printf '%s' "$s" || printf 'unsent'
}

date_of() {   # leading YYYY-MM-DD of the name, else the modification date
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*) printf '%s' "${1:0:10}" ;;
    *) date -r "$DIR/$1" +%Y-%m-%d 2>/dev/null || printf '?' ;;
  esac
}

size_of() {
  if [ -d "$DIR/$1" ]; then printf 'dir'; else wc -c < "$DIR/$1" | tr -d ' '; fi
}

build_index() {
  local tmp n
  tmp=$(mktemp "$DIR/.INDEX.XXXXXX")
  {
    echo "# Index of megavibe-deliverables"
    echo
    echo "Written by deliverables-index.sh, never by hand. One line per entry: name | date | size | state."
    echo "State: sent <date> (delivered with SendUserFile), skipped: <reason>, a URL (hosted mirror), or unsent."
    echo
    while IFS= read -r n; do
      printf '%s | %s | %s | %s\n' "$n" "$(date_of "$n")" "$(size_of "$n")" "$(state_of "$n")"
    done < <(entries)
  } > "$tmp"
  mv -f "$tmp" "$DIR/INDEX.md"
}

case "$CMD" in
  unsent)
    while IFS= read -r n; do
      [ "$(state_of "$n")" = unsent ] && printf '%s\n' "$n"
    done < <(entries) || true ;;
  index) build_index; echo "wrote $DIR/INDEX.md" ;;
  mark)
    [ $# -ge 2 ] || { echo "usage: deliverables-index.sh mark NAME STATE..." >&2; exit 2; }
    NAME="$1"; shift
    case "$NAME" in */*|.*|""|*[[:cntrl:]]*) echo "error: NAME must be one entry of the folder (no slash, no leading dot)" >&2; exit 2 ;; esac
    case "$NAME" in STATUS.md|README.md|INDEX.md) echo "error: $NAME is not an indexed entry" >&2; exit 2 ;; esac
    [ -e "$DIR/$NAME" ] || { echo "error: no such entry in $DIR: $NAME" >&2; exit 1; }
    STATE=$(printf '%s' "$*" | tr -d '\r' | tr '\t\n' '  ' | LC_ALL=C tr -cd ' -~' | cut -c1-200)
    [ -n "$STATE" ] || { echo "error: empty state" >&2; exit 2; }
    printf '%s\t%s\n' "$NAME" "$STATE" >> "$LEDGER"
    build_index ;;
  -h|--help) awk 'NR >= 2 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0" ;;
  *) echo "usage: deliverables-index.sh unsent | mark NAME STATE... | index [--dir DIR first] | where NAME|PATH | projects | register [PATH] | check FILE" >&2; exit 2 ;;
esac
