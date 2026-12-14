#!/bin/bash
# deliverables-index.sh where / register / projects / check, and the after-edit.sh note.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/deliverables-where.XXXXXX")
trap 'rm -rf "$T"' EXIT
T=$(cd -P "$T" && pwd)
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1
unset MEGAVIBE_HOME MEGAVIBE_DELIVERABLES_DIR
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL="fixture$(printf '\100')example.invalid" GIT_COMMITTER_EMAIL="fixture$(printf '\100')example.invalid"
DI="$REPO/scripts/deliverables-index.sh"
REG="$HOME/.megavibe/state/projects.list"
fail=0
ok()   { printf 'ok   %s\n' "$1"; }
bad()  { printf 'FAIL %s\n' "$1"; fail=1; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] want [$3]"; fi; }

mkdir -p "$HOME" "$T/src/alpha/megavibe-deliverables" "$T/src/beta/megavibe-deliverables/sub" "$T/src/Gamma-Two/megavibe-deliverables" \
  "$T/a/dup/megavibe-deliverables" "$T/b/dup/megavibe-deliverables" "$T/src/plain" "$T/docs"
( cd "$T/src/alpha" && git init -q && printf 'megavibe-deliverables\n' > .gitignore && git add .gitignore && git -c commit.gpgsign=false commit -qm init && git worktree add -q "$T/wt-alpha" -b wt )
ln -s "$T/src/alpha/megavibe-deliverables" "$T/wt-alpha/megavibe-deliverables"

# --- registry starts empty: a single-project user sees nothing ---
expect "projects empty" "$(bash "$DI" projects)" ""
so=$(bash "$DI" where alpha 2>"$T/err") && bad "unknown name must fail" || ok "unknown name refused"
expect "unknown name: nothing on stdout" "$so" ""
case "$(cat "$T/err")" in *"no registered project named alpha"*) ok "refusal names the problem" ;; *) bad "refusal text: $(cat "$T/err")" ;; esac

# --- register: idempotent, a worktree maps to its main checkout, outside-project refused ---
( cd "$T/src/alpha" && bash "$DI" register )
( cd "$T/src/alpha" && bash "$DI" register . )
bash "$DI" register "$T/wt-alpha"
expect "register idempotent, worktree -> main" "$(cat "$REG")" "$T/src/alpha"
bash "$DI" register "$T/src/beta/megavibe-deliverables/sub"
bash "$DI" register "$T/src/Gamma-Two"
bash "$DI" register "$T/a/dup"; bash "$DI" register "$T/b/dup"
bash "$DI" register "$T/src/plain" 2>/dev/null && bad "register outside a project must fail" || ok "register outside a project refused"
bash "$DI" register "$T/docs" 2>/dev/null && bad "documents folder must not register" || ok "documents folder not registered"
expect "registry lines" "$(wc -l < "$REG" | tr -d ' ')" 5

# --- where ---
expect "where name" "$(bash "$DI" where alpha)" "$T/src/alpha/megavibe-deliverables"
expect "where name, case ignored" "$(bash "$DI" where gamma-two)" "$T/src/Gamma-Two/megavibe-deliverables"
expect "where path" "$(bash "$DI" where "$T/src/beta/megavibe-deliverables/sub")" "$T/src/beta/megavibe-deliverables"
expect "where worktree path -> main" "$(bash "$DI" where "$T/wt-alpha")" "$T/src/alpha/megavibe-deliverables"
expect "where relative path" "$(cd "$T/src" && bash "$DI" where ./beta)" "$T/src/beta/megavibe-deliverables"
out=$(bash "$DI" where dup 2>&1 >/dev/null) && bad "ambiguous must fail" || ok "ambiguous refused"
case "$out" in *"$T/a/dup"*"$T/b/dup"*) ok "ambiguous lists candidates" ;; *) bad "ambiguous text: $out" ;; esac
expect "ambiguous prints nothing on stdout" "$(bash "$DI" where dup 2>/dev/null || true)" ""
bash "$DI" where "$T/docs" >/dev/null 2>&1 && bad "outside path must fail" || ok "outside path refused"
bash "$DI" where "$T/nope/x" >/dev/null 2>&1 && bad "missing path must fail" || ok "missing path refused"
mv "$T/src/Gamma-Two" "$T/src/gone"
bash "$DI" where gamma-two >/dev/null 2>&1 && bad "moved project must not resolve" || ok "moved project not resolved"
mv "$T/src/gone" "$T/src/Gamma-Two"
# --- most specific wins: repo inside an area, area only, unknown, tie ---
mkdir -p "$T/area/megavibe-deliverables" "$T/area/core/megavibe-deliverables" "$T/area/zeta/megavibe-deliverables" "$T/area/bare/src" "$T/zeta/megavibe-deliverables"
mv "$T/area" "$T/zeta-area"
A="$T/zeta-area"; mkdir -p "$A/zeta-area/megavibe-deliverables"
( cd "$A/bare" && git init -q )
for r in "$A" "$A/core" "$A/zeta-area"; do bash "$DI" register "$r"; done
expect "repo inside area: path picks the repo" "$(bash "$DI" where "$A/core" 2>/dev/null)" "$A/core/megavibe-deliverables"
expect "repo inside area: no area note" "$(bash "$DI" where "$A/core" 2>&1 >/dev/null)" ""
expect "repo inside area: same name, nested match wins" "$(bash "$DI" where zeta-area 2>/dev/null)" "$A/zeta-area/megavibe-deliverables"
expect "area only: repo without a folder falls back to the area" "$(bash "$DI" where "$A/bare/src" 2>/dev/null)" "$A/megavibe-deliverables"
case "$(bash "$DI" where "$A/bare/src" 2>&1 >/dev/null)" in *"has no megavibe-deliverables/ folder"*"area around it"*) ok "area only: says so" ;; *) bad "area only note" ;; esac
case "$(bash "$DI" where "$A" 2>&1 >/dev/null)" in *"area-level folder"*core*) ok "area path: says it is an area" ;; *) bad "area path note" ;; esac
bash "$DI" where no-such-project >/dev/null 2>&1 && bad "unknown name must fail" || ok "unknown name refused"
bash "$DI" register "$T/zeta"
expect "nested name unaffected by an unrelated project" "$(bash "$DI" where zeta-area 2>/dev/null)" "$A/zeta-area/megavibe-deliverables"
mkdir -p "$T/other/zeta-area/megavibe-deliverables"; bash "$DI" register "$T/other/zeta-area"
bash "$DI" where zeta-area >/dev/null 2>&1 && bad "tie must fail" || ok "tie between equally specific matches refused"
case "$(bash "$DI" where zeta-area 2>&1 >/dev/null)" in *"equally specific"*) ok "tie says why" ;; *) bad "tie text" ;; esac
( cd "$T/src/alpha" && git worktree add -q "$T/src/alpha/.wt/inner" -b inner )
expect "worktree inside its main checkout: no fallback note" "$(bash "$DI" where "$T/src/alpha/.wt/inner" 2>&1 >/dev/null)" ""
expect "worktree inside its main checkout: main folder" "$(bash "$DI" where "$T/src/alpha/.wt/inner" 2>/dev/null)" "$T/src/alpha/megavibe-deliverables"
grep -vxF -e "$A" -e "$A/core" -e "$A/zeta-area" -e "$T/zeta" -e "$T/other/zeta-area" "$REG" > "$REG.tmp"; mv "$REG.tmp" "$REG"

# the original subcommands still work and still need the folder
printf x > "$T/src/alpha/megavibe-deliverables/2026-01-01-a.md"
expect "unsent unchanged" "$(cd "$T/src/alpha" && bash "$DI" unsent)" "2026-01-01-a.md"

# --- check ---
D="$T/src/alpha/megavibe-deliverables"
printf '# Notes\nnothing here\n' > "$D/2026-01-02-beta-deck.md"
expect "check: file name" "$(bash "$DI" check "$D/2026-01-02-beta-deck.md" | grep -c 'its file name names the registered project beta')" 1
printf '# Beta investor update\nbody\n' > "$D/2026-01-03-update.md"
expect "check: title" "$(bash "$DI" check "$D/2026-01-03-update.md" | grep -c 'its title names the registered project beta')" 1
printf '# Update\nbeta beta beta beta beta\n' > "$D/2026-01-04-text.md"
expect "check: text, 5 mentions" "$(bash "$DI" check "$D/2026-01-04-text.md" | grep -c 'its text names')" 1
printf '# Update\nalpha uses beta beta beta beta beta\n' > "$D/2026-01-05-mixed.md"
expect "check: own name mentioned -> quiet" "$(bash "$DI" check "$D/2026-01-05-mixed.md")" ""
printf '# Alphabet soup\nbetamax alphabeta betas betamax betabeta betax\n' > "$D/2026-01-06-words.md"
expect "check: whole words only" "$(bash "$DI" check "$D/2026-01-06-words.md")" ""
printf '# Own\nalpha\n' > "$D/2026-01-07-alpha.md"
expect "check: own project quiet" "$(bash "$DI" check "$D/2026-01-07-alpha.md")" ""
expect "check: via worktree link, own name from main" "$(bash "$DI" check "$T/wt-alpha/megavibe-deliverables/2026-01-07-alpha.md")" ""
mkdir -p "$D/2026-01-08-gamma-two-pack"; printf x > "$D/2026-01-08-gamma-two-pack/NOTE.md"
expect "check: subfolder name" "$(bash "$DI" check "$D/2026-01-08-gamma-two-pack/NOTE.md" | grep -c 'Gamma-Two')" 1
expect "check: outside a deliverables folder" "$(bash "$DI" check "$T/src/alpha/.gitignore")" ""
printf '# Beta\n' > "$T/src/beta/megavibe-deliverables/2026-01-09-beta.md"
expect "check: right folder quiet" "$(bash "$DI" check "$T/src/beta/megavibe-deliverables/2026-01-09-beta.md")" ""

# review fixes: the note names the folder `where` picks; ties, short names, Setext titles, CDPATH, case variants
mkdir -p "$T/ar/kit/megavibe-deliverables" "$T/ar/kit/kit/megavibe-deliverables" "$T/ar/xy/megavibe-deliverables"
bash "$DI" register "$T/ar/kit"; bash "$DI" register "$T/ar/kit/kit"; bash "$DI" register "$T/ar/xy"
printf '# Kit review\n' > "$D/2026-01-10-k.md"
case "$(bash "$DI" check "$D/2026-01-10-k.md")" in *"belongs in $T/ar/kit/kit/megavibe-deliverables/"*) ok "check: note names the nested repo, as where does" ;; *) bad "check same-name target: $(bash "$DI" check "$D/2026-01-10-k.md")" ;; esac
mkdir -p "$T/ar2/kit/megavibe-deliverables"; bash "$DI" register "$T/ar2/kit"
case "$(bash "$DI" check "$D/2026-01-10-k.md")" in *"several equally specific"*) ok "check: a tie is named as a tie" ;; *) bad "check tie" ;; esac
printf 'x\n' > "$D/2026-01-11-xy.md"
expect "check: a 2-letter name in the file name" "$(bash "$DI" check "$D/2026-01-11-xy.md" | grep -c 'registered project xy')" 1
printf 'Xy plan\n=======\nbody\n' > "$D/2026-01-12-plan.md"
expect "check: Setext title" "$(bash "$DI" check "$D/2026-01-12-plan.md" | grep -c 'its title names the registered project xy')" 1
printf 'xy xy xy xy xy\n' > "$D/2026-01-13-body.md"
expect "check: short names never match on body text alone" "$(bash "$DI" check "$D/2026-01-13-body.md")" ""
mkdir -p "$T/cd/beta/megavibe-deliverables"
expect "where: CDPATH ignored" "$(cd "$T/src" && CDPATH="$T/cd" bash "$DI" where beta/megavibe-deliverables)" "$T/src/beta/megavibe-deliverables"
printf '# Beta deck\n' > "$D/2026-01-14-b.md"
expect "check: through the worktree link, same note as the physical path" "$(bash "$DI" check "$T/wt-alpha/megavibe-deliverables/2026-01-14-b.md")" "$(bash "$DI" check "$D/2026-01-14-b.md")"
[ -n "$(bash "$DI" check "$T/wt-alpha/megavibe-deliverables/2026-01-14-b.md")" ] && ok "check: through the worktree link, a note" || bad "check through link silent"
if [ -d "$T/SRC/ALPHA" ]; then bash "$DI" register "$T/SRC/ALPHA"; expect "case variant: no false tie" "$(bash "$DI" where alpha 2>/dev/null)" "$T/src/alpha/megavibe-deliverables"; else ok "case variant: skipped (case-sensitive volume)"; fi
KD="$T/ar/kit/megavibe-deliverables"; printf '# Kit review\n' > "$KD/2026-01-15-k.md"
grep -vxF "$T/ar2/kit" "$REG" > "$REG.tmp"; mv "$REG.tmp" "$REG"
case "$(bash "$DI" check "$KD/2026-01-15-k.md")" in *"belongs in $T/ar/kit/kit/megavibe-deliverables/"*) ok "check: area x -> repo x inside it is noted" ;; *) bad "check area->repo same name" ;; esac
printf '# Kit review\n' > "$T/ar/kit/kit/megavibe-deliverables/2026-01-15-k.md"
expect "check: repo x about x is quiet" "$(bash "$DI" check "$T/ar/kit/kit/megavibe-deliverables/2026-01-15-k.md")" ""
printf '# Dup notes\n' > "$T/a/dup/megavibe-deliverables/2026-01-16-dup.md"
expect "check: a tie that includes this project is quiet" "$(bash "$DI" check "$T/a/dup/megavibe-deliverables/2026-01-16-dup.md")" ""
printf '\nXy plan\n=======\n' > "$D/2026-01-17-p.md"
expect "check: Setext title after a blank line" "$(bash "$DI" check "$D/2026-01-17-p.md" | grep -c 'its title names the registered project xy')" 1
printf -- '---\ntitle: Xy plan\n---\nbody\n' > "$D/2026-01-18-p.md"
expect "check: YAML front-matter title" "$(bash "$DI" check "$D/2026-01-18-p.md" | grep -c 'its title names the registered project xy')" 1
printf '# Betamax soup\n' > "$D/2026-01-19-p.md"
expect "check: whole words only in a title" "$(bash "$DI" check "$D/2026-01-19-p.md")" ""
mkdir -p "$T/ar/it's/megavibe-deliverables"; bash "$DI" register "$T/ar/it's"; printf "# it's plan\n" > "$D/2026-01-20-p.md"
case "$(bash "$DI" check "$D/2026-01-20-p.md")" in *"where 'it'\\''s'"*) ok "check: apostrophe quoted for the shell" ;; *) bad "apostrophe: $(bash "$DI" check "$D/2026-01-20-p.md")" ;; esac
mkdir -p "$T/case/Repo/megavibe-deliverables"; ( cd "$T/case/Repo" && git init -q && git -c commit.gpgsign=false commit -q --allow-empty -m i && git worktree add -q "$T/case/Repo/WT" -b w2 ); mkdir -p "$T/case/Repo/WT/megavibe-deliverables"
if [ -d "$T/case/repo/wt" ]; then [ "$(bash "$DI" where "$T/case/repo/wt" 2>/dev/null)" -ef "$T/case/Repo/megavibe-deliverables" ] && ok "where: case-variant spelling of a worktree maps to main" || bad "where: case-variant worktree"; fi
grep -vxF -e "$T/ar/it's" "$REG" > "$REG.tmp"; mv "$REG.tmp" "$REG"
for f in "$D"/2026-01-1[7-9]-*.md "$D"/2026-01-20-*.md "$KD/2026-01-15-k.md" "$T/ar/kit/kit/megavibe-deliverables/2026-01-15-k.md" "$T/a/dup/megavibe-deliverables/2026-01-16-dup.md"; do mv "$f" "$T/"; done
# (a --separate-git-dir main checkout is not covered: git records no path for it, so its worktrees resolve to themselves)
( cd "$T/src/alpha" && git worktree add -q "$T/src/beta/wt2" -b w4 ); mkdir -p "$T/src/beta/wt2/inner/sub"; ( cd "$T/src/beta/wt2/inner" && git init -q )
[ "$(bash "$DI" where "$T/src/beta/wt2/inner/sub" 2>/dev/null)" -ef "$T/src/alpha/megavibe-deliverables" ] && ok "where: repo nested in a folderless worktree inside another project maps to the worktree's main" || bad "nested repo in worktree: $(bash "$DI" where "$T/src/beta/wt2/inner/sub" 2>&1)"
printf '  # Xy review\n' > "$D/2026-01-21-p.md"
expect "check: indented heading" "$(bash "$DI" check "$D/2026-01-21-p.md" | grep -c 'its title names')" 1
printf '<html><title>\nXy review</title>\n' > "$D/2026-01-22-p.html"
expect "check: <title> text on the next line" "$(bash "$DI" check "$D/2026-01-22-p.html" | grep -c 'its title names')" 1
printf -- '---\r\ntitle: Xy review\r\n---\r\nbody\r\n' > "$D/2026-01-23-p.md"
expect "check: CRLF front matter" "$(bash "$DI" check "$D/2026-01-23-p.md" | grep -c 'its title names')" 1
for f in "$D"/2026-01-2[1-3]-*; do mv "$f" "$T/"; done
mkdir -p "$T/AreaA/megavibe-deliverables" "$T/AreaB/megavibe-deliverables" "$T/AreaA/main"; ( cd "$T/AreaA/main" && git init -q && git -c commit.gpgsign=false commit -q --allow-empty -m i && git worktree add -q "$T/AreaB/wt" -b w5 )
[ "$(bash "$DI" where "$T/AreaB/wt" 2>/dev/null)" -ef "$T/AreaA/megavibe-deliverables" ] && ok "where: folderless main and worktree in different areas -> the main checkout's area" || bad "cross-area worktree: $(bash "$DI" where "$T/AreaB/wt" 2>&1)"
case "$(bash "$DI" where "$T/AreaB/wt" 2>&1 >/dev/null)" in *"area around it"*) ok "cross-area worktree: fallback said" ;; *) bad "cross-area note" ;; esac
printf '\357\273\277# Xy review\n' > "$D/2026-01-24-p.md"
expect "check: heading after a UTF-8 BOM" "$(bash "$DI" check "$D/2026-01-24-p.md" | grep -c 'its title names')" 1
mv "$D/2026-01-24-p.md" "$T/"
printf '<html><title lang="en">Xy investor update</title>\n' > "$D/2026-01-25-p.html"
expect "check: <title> with attributes" "$(bash "$DI" check "$D/2026-01-25-p.html" | grep -c 'its title names')" 1
mv "$D/2026-01-25-p.html" "$T/"
mkdir -p "$T/gnu"; printf '#!/bin/bash\ncase "$1" in -c) exec /usr/bin/stat -f "%%d:%%i" "$3" ;; -f) echo fs:1 ;; esac\n' > "$T/gnu/stat"; chmod +x "$T/gnu/stat"
expect "GNU stat (-f is filesystem status): distinct roots stay distinct" "$(PATH="$T/gnu:$PATH" bash "$DI" projects | wc -l | tr -d ' ')" "$(bash "$DI" projects | wc -l | tr -d ' ')"
expect "HOME unset: index still works" "$(cd "$T/src/alpha" && env -u HOME bash "$DI" index >/dev/null 2>&1; echo $?)" 0
grep -vxF -e "$T/ar/kit" -e "$T/ar/kit/kit" -e "$T/ar/xy" -e "$T/ar2/kit" -e "$T/SRC/ALPHA" "$REG" > "$REG.tmp"; mv "$REG.tmp" "$REG"
for f in "$D"/2026-01-1[0-4]-*.md; do mv "$f" "$T/"; done

# --- after-edit.sh: note once per file per session, verify.sh still runs; silent for a single project ---
mkdir -p "$HOME/.megavibe/scripts" "$T/src/alpha/.agent" "$T/src/alpha/.claude"
cp "$DI" "$HOME/.megavibe/scripts/deliverables-index.sh"
HOOK="$REPO/template/.claude/hooks/after-edit.sh"
run_hook() { (cd "$T/src/alpha" && jq -n --arg f "$1" '{session_id:"s1",tool_input:{file_path:$f}}' | bash "$HOOK"); }
o=$(run_hook "$D/2026-01-02-beta-deck.md")
expect "hook: note emitted" "$(printf '%s' "$o" | jq -r '.hookSpecificOutput.additionalContext' | grep -c 'registered project beta')" 1
expect "hook: second edit quiet" "$(run_hook "$D/2026-01-02-beta-deck.md")" ""
expect "hook: unrelated file quiet" "$(run_hook "$D/2026-01-07-alpha.md")" ""
printf '#!/bin/bash\necho verify-ran; exit 1\n' > "$T/src/alpha/.claude/verify.sh"; chmod +x "$T/src/alpha/.claude/verify.sh"
o=$(run_hook "$D/2026-01-03-update.md")
ctx=$(printf '%s' "$o" | jq -r '.hookSpecificOutput.additionalContext')
case "$ctx" in *"registered project beta"*"verify-ran"*) ok "hook: note and verify failure combined" ;; *) bad "hook combined: $ctx" ;; esac
o=$(cd "$T/src/alpha" && jq -n --arg f "$D/2026-01-07-alpha.md" '{session_id:"s9",tool_input:{file_path:$f}}' | env -u HOME bash "$HOOK")
case "$o" in *"verify-ran"*) ok "hook: HOME unset still runs verify.sh" ;; *) bad "hook HOME unset: $o" ;; esac
rm -f "$T/src/alpha/.agent/LOGS/.deliverables-warned.s1"; mkdir -p "$T/src/alpha/.agent/LOGS"; chmod 500 "$T/src/alpha/.agent/LOGS"
o=$(run_hook "$D/2026-01-03-update.md")
chmod 700 "$T/src/alpha/.agent/LOGS"
case "$(printf '%s' "$o" | jq -r '.hookSpecificOutput.additionalContext')" in *"verify-ran"*) ok "hook: unwritable marker still runs verify.sh" ;; *) bad "hook unwritable marker: $o" ;; esac
cp "$HOME/.megavibe/scripts/deliverables-index.sh" "$T/di.real"
printf '#!/bin/bash\n( sleep 30; echo late ) &\nsleep 30\n' > "$HOME/.megavibe/scripts/deliverables-index.sh"
t0=$(date +%s); o=$(run_hook "$D/2026-01-04-text.md"); t1=$(date +%s)
if [ $((t1 - t0)) -le 8 ]; then ok "hook: hanging helper cut off ($((t1 - t0)) s)"; else bad "hook: hanging helper took $((t1 - t0)) s"; fi
case "$o" in *"verify-ran"*) ok "hook: verify.sh ran after the cut-off" ;; *) bad "hook after cut-off: $o" ;; esac
cp "$T/di.real" "$HOME/.megavibe/scripts/deliverables-index.sh"
mv "$REG" "$REG.bak"; bash "$DI" register "$T/src/alpha"
rm -f "$T/src/alpha/.agent/LOGS/.deliverables-warned.s1"; rm -f "$T/src/alpha/.claude/verify.sh"
expect "hook: single registered project, silent" "$(run_hook "$D/2026-01-02-beta-deck.md")" ""

# --- on-session-start.sh registers the project ---
rm -f "$REG"
(cd "$T/src/beta" && mkdir -p .agent && printf '{"source":"startup","session_id":"s2"}' | bash "$REPO/template/.claude/hooks/on-session-start.sh" >/dev/null 2>&1 || true)
expect "session start registers" "$(cat "$REG" 2>/dev/null)" "$T/src/beta"
rm -f "$REG"; mkdir -p "$T/rs/scripts"; printf '#!/bin/bash\nexit 0\n' > "$T/rs/scripts/restart.sh"
(cd "$T/src/beta" && printf '{"source":"startup","session_id":"s3"}' | MEGAVIBE_HOME="$T/rs" MEGAVIBE_RESTART_PICKUP=1 bash "$REPO/template/.claude/hooks/on-session-start.sh" >/dev/null 2>&1 || true)
expect "session start registers before a restart pick-up ends the hook" "$(cat "$T/rs/state/projects.list" 2>/dev/null)" "$T/src/beta"

[ "$fail" = 0 ] && echo "PASS deliverables-where" || { echo "FAILED deliverables-where"; exit 1; }
