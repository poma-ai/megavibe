#!/bin/bash
set -euo pipefail

# Megavibe v3 — Project bootstrapper
# Usage: bash megavibe/init.sh /path/to/project
# Idempotent: always updates hooks (infrastructure), never overwrites .agent/ (user data).
#
# Prerequisite: run setup.sh first (installs tools + user-level CLAUDE.md).

if [ $# -lt 1 ]; then
  echo "Usage: bash $0 <project-path>"
  echo "Example: bash $0 /path/to/my-project"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE_DIR="${SCRIPT_DIR}/template"

PROJECT="${1%/}"

if [ ! -d "$PROJECT" ]; then
  echo "Error: $PROJECT is not a directory"
  exit 1
fi

# The home directory is never a project. Its .claude/ IS the user scope, so hooks
# installed here would be registered in ~/.claude/settings.json and fire in every
# project on the machine, twice where that project has its own; setup.sh then
# archived ~/.claude/hooks and the next launch from ~ put it back (nine archives
# on one machine by 2026-10-27). Exit 0, not 1, so a caller running this under
# set -e carries on; the launcher itself refuses $HOME before it gets here.
# -ef compares the inode, so a symlink or a differently-cased spelling on a
# case-insensitive volume is caught too (bash 3.2's pwd -P keeps the typed case).
if [ -n "${HOME:-}" ] && [ "$PROJECT" -ef "$HOME" ]; then
  echo "Note: $PROJECT is your home directory; megavibe does not install project hooks here"
  echo "  (its .claude/ is your user-level config). Launch inside a project for the full setup."
  exit 0
fi

# A checkout older than the installed megavibe must not install over it: a working
# copy left on an old branch silently replaced a project's newer hooks and rules.
# Offline: refuse only when SCRIPT_DIR is itself a git work tree, the installed
# commit ($MEGAVIBE_HOME/version) is a full id of a commit this repo knows, and HEAD is a
# strict ancestor of it. Anything else (not git, version "3", unknown, equal,
# newer, diverged) installs as before. The same test guards the launcher's repo sync.
_stale_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY \
      -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE git "$@"
}
_top="$(_stale_git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
if [ "${MEGAVIBE_INIT_ALLOW_STALE:-}" != 1 ] && [ -n "$_top" ] && [ "$_top" -ef "$SCRIPT_DIR" ]; then
  _mvh="${MEGAVIBE_HOME:-$HOME/.megavibe}"
  _inst=""
  [ -r "$_mvh/version" ] && _inst="$(tr -d '[:space:]' < "$_mvh/version" 2>/dev/null || true)"
  _head="$(_stale_git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)"
  if [[ "$_inst" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] && [ -n "$_head" ] && [ "$_head" != "$_inst" ] \
     && [ "$(_stale_git -C "$SCRIPT_DIR" cat-file -t "$_inst" 2>/dev/null || true)" = commit ] \
     && _stale_git -C "$SCRIPT_DIR" merge-base --is-ancestor "$_head" "$_inst" 2>/dev/null; then
    {
      echo "Refusing to install: this megavibe checkout is older than the installed megavibe."
      echo "  checkout:  $SCRIPT_DIR at $_head"
      echo "  installed: $_inst"
      echo "Installing from it would overwrite newer hooks and rules with older ones. Either:"
      printf '  1. run %q %q (the installed copy);\n' "$_mvh/init.sh" "$PROJECT"
      printf '  2. update this checkout (git -C %q switch main && git -C %q pull; works from a detached HEAD too);\n' "$SCRIPT_DIR" "$SCRIPT_DIR"
      printf '  3. MEGAVIBE_INIT_ALLOW_STALE=1 bash %q %q to install from it anyway.\n' "$0" "$PROJECT"
    } >&2
    exit 1
  fi
fi

# --- Check prerequisites ---
if ! command -v jq &>/dev/null; then
  echo "Warning: jq is not installed. Hooks require jq to function."
  echo "  Run 'bash megavibe/setup.sh' first, or install jq manually."
  echo "  Continuing anyway (hooks will be inert until jq is available)."
  echo ""
fi

if [ ! -f "$HOME/.claude/CLAUDE.md" ] || ! grep -q "megavibe-v3" "$HOME/.claude/CLAUDE.md" 2>/dev/null; then
  echo "Note: Megavibe protocol not found in ~/.claude/CLAUDE.md."
  echo "  Run 'bash megavibe/setup.sh' to install it."
  echo ""
fi

echo "Bootstrapping Megavibe in: $PROJECT"

# Refuse external opt-out targets before installing or changing any project files.
python3 "$SCRIPT_DIR/scripts/project-files.py" validate-optout "$PROJECT"

# --- Create directories ---
mkdir -p "$PROJECT/.agent/events"
mkdir -p "$PROJECT/.agent/RESEARCH"
mkdir -p "$PROJECT/.agent/ASSETS"
mkdir -p "$PROJECT/.agent/PLANS"
mkdir -p "$PROJECT/.agent/LOGS/transcripts"
mkdir -p "$PROJECT/.agent/sessions"
mkdir -p "$PROJECT/.claude/hooks"
mkdir -p "$PROJECT/.claude/rules"

# ─── Atomic file install ─────────────────────────────────────────────
#
# Never `cp` onto a path a live process may be executing or reading. `cp` opens
# the destination O_TRUNC on the same inode, so a running bash — which reads
# scripts lazily by byte offset — can resume mid-token, and a hook caught
# mid-read sees a truncated file. Write to a temp beside the destination and
# rename(): the swap is atomic and every open fd keeps the intact old inode.
#
# Symlinked destinations are resolved first, so the target is replaced and the
# link survives — matching what plain `cp` did.

# Mode of a file, portably: BSD stat and GNU stat disagree on the flag.
stat_mode() {
  # BSD and GNU stat are probed SEPARATELY and each answer validated. Chained
  # with ||, GNU stat reads `-f` as --file-system and takes both arguments as
  # operands: it prints filesystem info for the file, fails on the format
  # string, and the fallback then appends its number to that text, which
  # chmod rejects (the launcher's lock code hit the same trap).
  local m
  m=$(stat -f '%Lp' "$1" 2>/dev/null) || m=""
  case "$m" in ''|*[!0-7]*) m=$(stat -c '%a' "$1" 2>/dev/null) || m="" ;; esac
  case "$m" in ''|*[!0-7]*) return 1 ;; esac
  printf '%s\n' "$m"
}

# Resolve a path through its symlink chain. POSIX only: BSD readlink has no -f.
# Fails past 40 hops rather than returning a still-symlinked path, which the
# caller would then replace instead of following.
resolve_link() {
  local p="$1" link n=0
  while [ -L "$p" ]; do
    if [ "$n" -ge 40 ]; then return 1; fi
    link="$(readlink "$p")"
    case "$link" in
      /*) p="$link" ;;
      *)  p="$(dirname "$p")/$link" ;;
    esac
    n=$((n + 1))
  done
  printf '%s\n' "$p"
}

# atomic_install SRC DST [MODE]
#
# MODE, when given, is forced. Pass it for anything that must be executable to
# work — `cp` onto an existing file kept the *destination's* mode, so a
# repo-side mode slip stayed invisible on upgrades and only broke fresh
# installs. When MODE is omitted the destination's current mode is preserved
# (falling back to the source's when creating), which is exactly what plain
# `cp` did: user files never get silently widened.
atomic_install() {
  local src="$1" dst_orig="$2" mode="${3:-}" dst was_link=0 m
  if [ ! -f "$src" ]; then return 1; fi
  [ -L "$dst_orig" ] && was_link=1
  dst="$(resolve_link "$dst_orig")" || dst=""

  # One ATTEMPT = stage + chmod + rename, with its own cleanup. Keeping those
  # together is what makes the fallback below correct: a target whose directory
  # accepts a temp file but refuses the rename (immutable file, sticky
  # directory) used to abort the whole install, and a target whose parent has
  # gone missing returned before any fallback could run. Both left a hook
  # broken on every launch.
  _ai_attempt() {
    local d="$1" want="$2" t dd
    # `cp SRC DIR` copies INTO the directory; renaming would hide the temp
    # inside it and leave the intended name untouched. Refuse rather than
    # half-work. This test MUST precede the `mv` below: GNU mv moves a file
    # INTO a symlink-to-directory, and `[ -d ]` is true for such a link on
    # both platforms, so this is what stops that.
    if [ -d "$d" ]; then return 1; fi
    dd="$(dirname "$d")"
    if [ ! -d "$dd" ]; then return 1; fi
    # The redirect belongs INSIDE the substitution: on the assignment it does
    # not suppress mktemp's stderr, and a refused destination then printed
    # "Permission denied" on every launch.
    t="$(mktemp "$dd/.$(basename "$d").XXXXXX" 2>/dev/null)" || return 1
    [ -n "$t" ] || return 1
    if ! cp "$src" "$t" 2>/dev/null; then _ai_rm "$t"; return 1; fi
    # A forced mode that cannot be applied is a failed install, not a warning:
    # a 0644 hook is silently dead.
    if [ -n "$want" ] && ! chmod "$want" "$t" 2>/dev/null; then _ai_rm "$t"; return 1; fi
    # rename(2) over the path, so a symlinked destination is REPLACED rather
    # than written through, and the file appears atomically. Deliberately no
    # `rm` first: unlinking before the rename opened a window where the file
    # did not exist, and made a later failure delete it outright.
    if ! mv -f "$t" "$d" 2>/dev/null; then _ai_rm "$t"; return 1; fi
    return 0
  }
  # A cleanup that is itself refused leaves a dot-file nobody will ever find,
  # in a directory that may not even be listable. Say so.
  _ai_rm() {
    rm -f "$1" 2>/dev/null || echo "  note: could not remove temp file $1" >&2
  }

  # Mode is decided BEFORE any destination switch, from the resolved target
  # first. Reading it after switching picked up the source's mode instead, which
  # silently widened a 0600 settings.json to 0644 — this function's contract is
  # that permissions are never widened by accident. The final `stat_mode "$src"`
  # is a floor: without it a failing stat left the mode empty and the file kept
  # mktemp's 0600, which is narrower than the destination had.
  m="$mode"
  if [ -z "$m" ]; then
    if [ -n "$dst" ] && [ -e "$dst" ]; then m="$(stat_mode "$dst" || true)"
    elif [ -e "$dst_orig" ]; then m="$(stat_mode "$dst_orig" || true)"; fi
    [ -n "$m" ] || m="$(stat_mode "$src" || true)"
  fi

  if [ -n "$dst" ] && _ai_attempt "$dst" "$m"; then return 0; fi

  # The target failed. If the destination was a SYMLINK, install at the link
  # path instead, replacing the link with a real file.
  #
  # Why: resolve_link follows the link on purpose, so someone who symlinks a
  # file somewhere deliberate keeps that layout. But a link can point at a file
  # the OS refuses to give us — on macOS, an iCloud Drive file that has been
  # EVICTED carries the `dataless` flag with `blocks=0`, and both reads and
  # writes fail with EPERM while the mode bits and access() still report it
  # readable and writable. That cannot be predicted, only attempted. Unfixed it
  # broke every launch and left registered hooks unreadable, and an unreadable
  # hook does not run: it exits 126, silently.
  #
  # Eviction is in principle transient (`brctl download <path>` rematerialises
  # it), so replacing the link is a one-way response to a recoverable state.
  # That trade is deliberate HERE because everything installed through this
  # function is TEMPLATE-GENERATED — hooks, settings, statusline — so the
  # content being written is the authoritative copy, replacing the link loses
  # nothing, and the old target is left untouched for whoever wants it back.
  # Authored content is never installed through this path.
  #
  # LIMITATION: only a symlinked LEAF is recovered. If the containing directory
  # is itself a symlink into a refusing location, there is no link at this path
  # to replace, and the install fails loudly below instead.
  if [ "$was_link" = 1 ] && _ai_attempt "$dst_orig" "$m"; then
    if [ -z "$dst" ]; then
      echo "  note: $(basename "$dst_orig") was an unresolvable symlink — installed as a real file" >&2
    else
      echo "  note: $(basename "$dst_orig") was a symlink to a destination that refused the write — installed as a real file" >&2
    fi
    return 0
  fi
  # Loud. Callers are bare under `set -e`, so a silent return 1 aborts the run
  # without naming the file — which is how the original breakage went unnoticed.
  echo "  ERROR: could not install $(basename "$dst_orig") at $dst_orig${dst:+ (resolved: $dst)}" >&2
  return 1
}

# atomic_install_dir SRC DST
#
# Replaces a whole tree with two renames instead of `rm -rf` plus a
# multi-second `cp -R`, which leaves the tree missing or half-populated for
# anything reading it concurrently. NOT atomic — POSIX rename() cannot swap two
# non-empty directories — so a reader can still catch a sub-millisecond window
# where DST does not exist. That is strictly better than the old window, not a
# guarantee of absence.
atomic_install_dir() {
  local src="$1" dst="$2" tmp old dstdir
  if [ ! -d "$src" ]; then return 1; fi
  dst="$(resolve_link "$dst")" || return 1
  dstdir="$(dirname "$dst")"
  if [ ! -d "$dstdir" ]; then return 1; fi
  tmp="$(mktemp -d "$dstdir/.$(basename "$dst").XXXXXX")" || return 1
  old="$tmp.old"
  if ! cp -R "$src/." "$tmp/"; then rm -rf "$tmp"; return 1; fi
  if [ -e "$dst" ] && ! mv "$dst" "$old"; then rm -rf "$tmp"; return 1; fi
  if ! mv "$tmp" "$dst"; then
    # Restoring is the last line of defence; if it fails the tree is gone and
    # the user needs the path, not a silent return.
    if [ -e "$old" ] && ! mv "$old" "$dst"; then
      echo "ERROR: could not restore $dst — the previous tree is at $old" >&2
    fi
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$old"
  return 0
}

# --- Helper: copy only if file doesn't exist (for user data) ---
copy_if_missing() {
  local src="$1"
  local dst="$2"
  if [ -f "$dst" ]; then
    echo "  skip: $dst (already exists)"
  else
    cp "$src" "$dst"
    echo "  created: $dst"
  fi
}

# --- Hook scripts (infrastructure — always overwrite) ---
# Hook files go in BEFORE settings.json names them. The other order left a
# window where a killed run (Ctrl-C, timeout) had registered hooks that did
# not exist yet, safety hooks included, and every tool call in the next
# session failed on them until init.sh ran again.
HOOKS_MISSING=0
# block-disk-growth.sh is a no-op for cached registrations in running sessions.
# Keep syncing this retired hook so an older command parser cannot keep running.
for hook in log-tool-event.sh block-disk-growth.sh block-dangerous-bash.sh env-dump-guard.sh block-public-push.sh rm-to-trash.sh block-stray-working-context.sh block-permission-hooks.sh nudge-native-tools.sh nudge-quiet-bash.sh enforce-pr-format.sh after-edit.sh reindex-agent.sh on-compact.sh on-pre-compact.sh on-session-start.sh on-session-end.sh scratch-end.sh scratch-tmpdir.sh scratch-orphans.sh start-context-watcher.sh start-poma-serve.sh revive-watcher.sh augment-search.sh resize-image.sh read-delta.sh read-coverage.sh truncate-verbose-bash.sh nudge-restart.sh announce-update.sh watch-background.sh redact-secrets.sh compaction-autopilot.sh compact-readiness.sh compact-window.sh agent-log.sh cloud-token.sh disk-check.sh disk-midsession.sh usage-advisory.sh status-sync.sh session-busy.sh rules-dedupe.sh trash-watch.sh phase-state.sh pr-review-overlap.sh; do
  if [ -f "$TEMPLATE_DIR/.claude/hooks/$hook" ]; then
    atomic_install "$TEMPLATE_DIR/.claude/hooks/$hook" "$PROJECT/.claude/hooks/$hook" 755
    echo "  synced: .claude/hooks/$hook"
  else
    echo "  skip: .claude/hooks/$hook (missing from template)"
    HOOKS_MISSING=$((HOOKS_MISSING + 1))
  fi
done
# Install the runner at the same user-level path the hook shell will expand.
GUARD_RUN="$HOME/.megavibe/scripts/guard-run.sh"
if [ -f "$SCRIPT_DIR/scripts/guard-run.sh" ] &&
   { [ ! -x "$GUARD_RUN" ] || ! cmp -s "$SCRIPT_DIR/scripts/guard-run.sh" "$GUARD_RUN"; }; then
  if mkdir -p "${GUARD_RUN%/*}" 2>/dev/null; then
    atomic_install "$SCRIPT_DIR/scripts/guard-run.sh" "$GUARD_RUN" 755 || true
  fi
fi

# Anchor to the physical project path so a moved symlink cannot break hooks.
expand_hook_commands() {
  local root runner=''
  root=$(cd "$PROJECT" && pwd -P) || return 1
  if [[ -f "$GUARD_RUN" && -x "$GUARD_RUN" ]]; then
    runner='"$HOME/.megavibe/scripts/guard-run.sh" '
  else
    echo "guard-run.sh not installed: PreToolUse guards fall back to plain hook paths and fail open if the project's .claude is removed" >&2
  fi
  jq --arg root "$root/" --arg runner "$runner" '
    .hooks.PreToolUse[]?.hooks[]? |= (
      if (.command? // "" | test("^\\.claude/hooks/(block-dangerous-bash|block-public-push|rm-to-trash|enforce-pr-format|block-stray-working-context|block-permission-hooks|env-dump-guard)\\.sh$"))
      then .command = $runner + (($root + .command) | @sh)
      else . end
    )
    | walk(if type == "object" and .command? and (.command | startswith(".claude/hooks/"))
           then .command = (($root + .command) | @sh) else . end)' "$@"
}

# --- Prepare complete registrations before the settings transaction ---
TEMPLATE_SETTINGS="$TEMPLATE_DIR/.claude/settings.json"
if ! command -v jq >/dev/null 2>&1; then
  echo "  warning: jq is unavailable; settings left unchanged" >&2
  atomic_install "$TEMPLATE_SETTINGS" "$PROJECT/.claude/settings.megavibe.json"
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$SCRIPT_DIR/scripts/project-files.py" ]; then
  echo "  error: python3 and scripts/project-files.py are required to safely update settings" >&2
  exit 1
fi
# Ignore final settings and staging files before rendering or publishing paths.
python3 "$SCRIPT_DIR/scripts/project-files.py" protect-metadata "$PROJECT"
SETTINGS_TMP=$(mktemp "$PROJECT/.claude/.megavibe-tmp-settings-template.XXXXXX")
trap 'rm -f "$SETTINGS_TMP" "$SETTINGS_TMP.filtered" 2>/dev/null || true' EXIT
expand_hook_commands "$TEMPLATE_SETTINGS" > "$SETTINGS_TMP"

# Install registrations absent from the fixed hook list before publication.
# A missing template file must never leave a dangling generated registration.
for _ref in $(jq -r '[.hooks // {} | .[]? | .[]? | .hooks[]? | .command // empty] | .[]' "$TEMPLATE_SETTINGS" \
              | grep -oE '\.claude/hooks/[A-Za-z0-9._-]+\.sh' | sort -u); do
  _base=$(basename "$_ref")
  [ -f "$PROJECT/.claude/hooks/$_base" ] && continue
  if [ -f "$TEMPLATE_DIR/.claude/hooks/$_base" ]; then
    atomic_install "$TEMPLATE_DIR/.claude/hooks/$_base" "$PROJECT/.claude/hooks/$_base" 755
    echo "  repaired: .claude/hooks/$_base (registered but not installed)"
  else
    jq --arg ref "$_ref" '
      .hooks |= with_entries(.value |= (
        map(.hooks |= map(select((.command // "" | contains($ref)) | not)))
        | map(select((.hooks | length) > 0))))' "$SETTINGS_TMP" > "$SETTINGS_TMP.filtered"
    mv -f "$SETTINGS_TMP.filtered" "$SETTINGS_TMP"
    echo "  unregistered: $_base (no such hook in the template)"
  fi
done

# Lock, snapshot, preserve ownership, merge, backup and publish in one helper.
# A concurrent edit aborts instead of replacing settings with a stale merge.
python3 "$SCRIPT_DIR/scripts/project-files.py" sync-settings "$PROJECT" < "$SETTINGS_TMP"
rm -f "$SETTINGS_TMP"
echo "  synced: .claude/settings.json (hooks)"

if [ "$HOOKS_MISSING" -gt 0 ]; then
  echo "" >&2
  echo "  ⚠  WARNING: $HOOKS_MISSING hook(s) missing from $TEMPLATE_DIR/.claude/hooks/" >&2
  echo "     Your ~/.megavibe/template/ is likely stale — the wrapper's template" >&2
  echo "     sync only runs when CLAUDE.md changes, not hooks/settings.json." >&2
  echo "     Immediate fix: rm -rf ~/.megavibe/template && \\" >&2
  echo "                    cp -R <megavibe-repo>/template ~/.megavibe/template" >&2
  echo "     Durable fix: update megavibe wrapper (post-Apr-9 uses diff -rq)." >&2
  echo "" >&2
fi

# --- Rule files (infrastructure — always overwrite) ---
# Claude Code also loads .claude/rules/ from every parent directory, so a
# megavibe project inside another (~/dev/proj under ~/dev) would load each
# rule twice. rules-dedupe.sh keeps one copy, at the top: it installs or
# refreshes this project's rules except those a megavibe parent carries, and
# removes the project's identical copies of those. Nested megavibe projects
# below this one get the same treatment, since this run's copies now cover them.
_dedupe="$TEMPLATE_DIR/.claude/hooks/rules-dedupe.sh"
if [ -f "$_dedupe" ]; then
  bash "$_dedupe" --init "$PROJECT" "$TEMPLATE_DIR/.claude/rules" | sed 's/^/  /'
  while IFS= read -r -d '' _rules_dir; do
    _nested="${_rules_dir%/.claude/rules}"
    [ "$_nested" = "$PROJECT" ] && continue
    # .agent/events is made by every init.sh run; a template's .agent has none.
    [ -d "$_nested/.agent/events" ] || continue
    # A project whose own hooks predate this has nothing to restore a removed
    # copy if this parent later loses it: its own next init.sh run handles it.
    [ -f "$_nested/.claude/hooks/rules-dedupe.sh" ] || continue
    # Both startup and resume must run the helper there, or a missing rule
    # could stay missing across resumed sessions.
    jq -e 'def reg($m): [.hooks.SessionStart[]? | select((.matcher // "") | split("|") | index($m))
                         | .hooks[]? | (.command // "")] | any(test("rules-dedupe\\.sh"));
           reg("startup") and reg("resume")' "$_nested/.claude/settings.json" >/dev/null 2>&1 || continue
    _out="$(bash "$_dedupe" "$_nested" "$TEMPLATE_DIR/.claude/rules")"
    [ -n "$_out" ] && echo "  ${_nested#"$PROJECT"/}: $_out"
  done < <(find "$PROJECT" -maxdepth 5 \( -name node_modules -o -name .git -o -name Library -o -name .venv -o -name venv -o -name .cache -o -name __pycache__ -o -name site-packages -o -name target -o -name dist -o -name build -o -name .next \) -prune \
             -o -type d -path '*/.claude/rules' -print0 2>/dev/null)
else
  for rule in "$TEMPLATE_DIR/.claude/rules/"*.md; do
    [ -f "$rule" ] || continue
    atomic_install "$rule" "$PROJECT/.claude/rules/$(basename "$rule")"
    echo "  synced: .claude/rules/$(basename "$rule")"
  done
fi

# --- Shared-knowledge detail (loaded on demand by rules/shared-memory.md) ---
if [ -f "$TEMPLATE_DIR/.claude/shared-memory-full.md" ]; then
  atomic_install "$TEMPLATE_DIR/.claude/shared-memory-full.md" "$PROJECT/.claude/shared-memory-full.md"
  echo "  synced: .claude/shared-memory-full.md"
fi

# --- verify.sh example (opt-in — inert until the user copies it into place) ---
if [ -f "$TEMPLATE_DIR/.claude/verify.sh.example" ]; then
  atomic_install "$TEMPLATE_DIR/.claude/verify.sh.example" "$PROJECT/.claude/verify.sh.example" 755
  echo "  synced: .claude/verify.sh.example (opt-in; cp to verify.sh to enable)"
fi

# --- Skills (infrastructure — always overwrite) ---
if [ -d "$TEMPLATE_DIR/.claude/skills" ]; then
  for skill_dir in "$TEMPLATE_DIR/.claude/skills/"*/; do
    [ -d "$skill_dir" ] || continue
    skill_name="$(basename "$skill_dir")"
    mkdir -p "$PROJECT/.claude/skills/$skill_name"
    skill_failed=0
    for skill_file in "$skill_dir"*; do
      [ -f "$skill_file" ] || continue
      atomic_install "$skill_file" "$PROJECT/.claude/skills/$skill_name/$(basename "$skill_file")" \
        || skill_failed=$((skill_failed + 1))
    done
    if [ "$skill_failed" -gt 0 ]; then
      echo "  warning: .claude/skills/$skill_name/ — $skill_failed file(s) failed to install" >&2
    else
      echo "  synced: .claude/skills/$skill_name/"
    fi
  done
fi

# --- Retired skills (a note only; megavibe never touches the folder) ---
# A skill megavibe renamed or dropped stays in projects that synced it earlier.
# When .claude/skills/<name>/SKILL.md is byte-identical to a version megavibe
# shipped (sha256 below), say so once per run and leave it for the user to
# remove. Anything else, including a hash that cannot be computed, is silent.
# Lines are name:successor:sha256[,sha256...]; add one when a skill is retired.
# The note stays silent for a skill the template still ships; "fold" = agent-log.sh fold.
RETIRED_SKILLS='
copy:clip:1dcee63c970fae444da9fa9db47dbcb2a802aad6b5e1e63984ca84976a6f4467
compact-context:fold:df074a540c95f3390243d81c88b39afcece39ffad7335d7a702531d661c322aa,efb7212e5ab2e8a0bf6e5d51835d6edd4601fa149da54800638f848f0d9574ac
prune-context:fold:22044701ff89b1a117e6a3f57b124bbd38d0ff75163813bf2167556f3c6ef9b0,3bf1283e656d155450a667880d4d7dd0767d91a72d3c0d88332bb77deea3acd9,50c773fc5c2a9056f9d80b9d0cd70eee17d73dd428e9e77c3fa1660e7c69462c,56ca6d5d255af725c84dec7464552eaf21bafa7602230499994f7b40c884366c,8077301d0137b4b9a3bddc5231dc0b1fb8566605cca619d4e577694eee525ed0,d2f08b59017890ee01159f49e754f9980e5632764140734d818c00efc8915f7a,e425acf9557617c8164bed8427770bb76a449fd790b0dadbca9817576ef3e86a,e878565fc7d5b764b3f59d01c423baf56bebce94a541306798a2983296889276
'
_sha256_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1" 2>/dev/null | cut -d' ' -f1
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" 2>/dev/null | cut -d' ' -f1
  else return 1; fi
}
while IFS= read -r _entry; do
  [ -n "$_entry" ] || continue
  _rname="${_entry%%:*}"; _rest="${_entry#*:}"; _rnew="${_rest%%:*}"; _rhashes="${_rest#*:}"
  [ -f "$TEMPLATE_DIR/.claude/skills/$_rname/SKILL.md" ] && continue   # still shipped: not retired
  _rfile="$PROJECT/.claude/skills/$_rname/SKILL.md"
  [ -f "$_rfile" ] || continue
  _have="$(_sha256_of "$_rfile")" || _have=""
  [ "${#_have}" -eq 64 ] || continue
  case "$_have" in *[!0-9a-f]*) continue ;; esac
  case ",$_rhashes," in
    *",$_have,"*)
      if [ "$_rnew" = "fold" ]; then _rwhy="use .claude/hooks/agent-log.sh fold instead"; else _rwhy="it is now /$_rnew"; fi
      _rlink=""
      if [ -L "$PROJECT/.claude" ] || [ -L "$PROJECT/.claude/skills" ] || [ -L "$PROJECT/.claude/skills/$_rname" ]; then
        _rlink=" (linked: $(cd "$PROJECT/.claude/skills/$_rname" 2>/dev/null && pwd -P || echo unresolved))"
      fi
      printf '  megavibe retired the /%s skill (%s): .claude/skills/%s/SKILL.md is megavibe'"'"'s old copy; check the folder for files of your own before removing it%s\n' \
        "$_rname" "$_rwhy" "$_rname" "$_rlink" ;;
  esac
done <<EOF
$RETIRED_SKILLS
EOF

# --- Agents (infrastructure — always overwrite) ---
if [ -d "$TEMPLATE_DIR/.claude/agents" ]; then
  mkdir -p "$PROJECT/.claude/agents"
  for agent in "$TEMPLATE_DIR/.claude/agents/"*.md; do
    [ -f "$agent" ] || continue
    atomic_install "$agent" "$PROJECT/.claude/agents/$(basename "$agent")"
    echo "  synced: .claude/agents/$(basename "$agent")"
  done
fi

# --- .agent starter files (user data — never overwrite) ---
# .gitignore is infrastructure (like hooks) — always sync from template
atomic_install "$TEMPLATE_DIR/.agent/.gitignore" "$PROJECT/.agent/.gitignore"
echo "  synced: .agent/.gitignore"
copy_if_missing "$TEMPLATE_DIR/.agent/FULL_CONTEXT.md" "$PROJECT/.agent/FULL_CONTEXT.md"
copy_if_missing "$TEMPLATE_DIR/.agent/DECISIONS.md" "$PROJECT/.agent/DECISIONS.md"
copy_if_missing "$TEMPLATE_DIR/.agent/TASKS.md" "$PROJECT/.agent/TASKS.md"
copy_if_missing "$TEMPLATE_DIR/.agent/LESSONS.md" "$PROJECT/.agent/LESSONS.md"
# WORKING_CONTEXT.md is now session-scoped (created at .agent/sessions/{sid}/ by hooks)

# --- CLAUDE.local.md — personal overrides (gitignored) ---
if [ ! -f "$PROJECT/CLAUDE.local.md" ]; then
  touch "$PROJECT/CLAUDE.local.md"
  echo "  created: CLAUDE.local.md (personal overrides, gitignored)"
else
  echo "  skip: CLAUDE.local.md (already exists)"
fi

# Add megavibe entries to .gitignore (idempotent)
GITIGNORE_ENTRIES=("CLAUDE.local.md" "events.jsonl" "/.megavibe-work/")
# Only add .claude/ subpaths if .claude/ isn't already gitignored as a whole
CLAUDE_SUBPATH_ENTRIES=(".claude/hooks/" ".claude/rules/" ".claude/shared-memory-full.md" ".claude/skills/" ".claude/agents/" ".claude/settings.json" ".claude/settings.json.megavibe-backup*" ".claude/settings.local.json.megavibe-backup*" ".claude/megavibe-files.json")
if [ -d "$PROJECT" ]; then
  [ -f "$PROJECT/.gitignore" ] || touch "$PROJECT/.gitignore"
  # If .claude/ is already ignored, skip all subpath entries
  if ! grep -qxF '.claude/' "$PROJECT/.gitignore" && ! grep -qxF '.claude' "$PROJECT/.gitignore"; then
    GITIGNORE_ENTRIES+=("${CLAUDE_SUBPATH_ENTRIES[@]}")
  fi
  # A last line without a newline would glue the next entry onto it (events.jsonlmegavibe-deliverables/).
  if [ -s "$PROJECT/.gitignore" ] && [ -n "$(tail -c1 "$PROJECT/.gitignore" 2>/dev/null)" ]; then
    echo >> "$PROJECT/.gitignore"
  fi
  for entry in "${GITIGNORE_ENTRIES[@]}"; do
    if ! grep -qF "$entry" "$PROJECT/.gitignore"; then
      echo "$entry" >> "$PROJECT/.gitignore"
      echo "  added $entry to .gitignore"
    fi
  done
  # A repository that tracks the folder on purpose (tracked files AND an explicit `!megavibe-deliverables` negation
  # in .gitignore, as an allow-list .gitignore has) is left alone: no rule appended, no warning. An appended rule
  # after the negation would silently keep every new deliverable out of git.
  _mvd_keep=0
  if [ -e "$PROJECT/.git" ] && grep -qxE '!/?megavibe-deliverables(/|/\*|/\*\*|/\*\*/)?[[:space:]]*' "$PROJECT/.gitignore" &&
     [ -n "$(git -C "$PROJECT" ls-files -- megavibe-deliverables 2>/dev/null | head -n 1)" ]; then
    _mvd_keep=1
  fi
  # The deliverables folder needs an EXACT rule (a comment or a negation that merely mentions the name is not one).
  # No trailing slash: "name/" matches directories only, and in a worktree the folder is a symlink.
  if [ "$_mvd_keep" = 1 ]; then
    # new files there must not be ignored by a later rule (an earlier megavibe appended one after the negation)
    _mvd_src=$(git -C "$PROJECT" check-ignore -v --no-index megavibe-deliverables/new-file.md 2>/dev/null | cut -f1) || _mvd_src=""
    case "${_mvd_src#*:*:}" in '!'*) _mvd_src="" ;; esac   # the last match is a negation: new files are kept
    [ -z "$_mvd_src" ] || echo "  warning: megavibe-deliverables/ is tracked on purpose, but new files there are still ignored by $_mvd_src; remove that line (an earlier megavibe may have appended it)" >&2
  elif ! grep -qxE '/?megavibe-deliverables/?' "$PROJECT/.gitignore"; then
    echo "megavibe-deliverables" >> "$PROJECT/.gitignore"
    echo "  added megavibe-deliverables to .gitignore"
  fi
  # A later negation (`!megavibe-deliverables/`) can override an exact rule that is already there: if git still
  # does not ignore the folder, append the rule again so the last match wins.
  # Only an exit status of exactly 1 means "not ignored": git answers 128 for a path behind a symlink (the folder
  # IS a symlink in a `megavibe worktree`), and that must not read as "not ignored" on every launch.
  if [ -e "$PROJECT/.git" ] && [ "$_mvd_keep" = 0 ]; then
    _probe="megavibe-deliverables"
    _rc=0; git -C "$PROJECT" check-ignore -q --no-index -- "$_probe" 2>/dev/null || _rc=$?   # (set -e: capture, never abort)
    if [ "$_rc" -eq 1 ]; then
      echo "megavibe-deliverables" >> "$PROJECT/.gitignore"
      echo "  added megavibe-deliverables to .gitignore again (a later rule had overridden it)"
    fi
  fi
  if [ "$_mvd_keep" = 0 ] && [ -n "$(git -C "$PROJECT" ls-files -- megavibe-deliverables 2>/dev/null | head -n 1)" ]; then
    echo "  warning: megavibe-deliverables/ is already tracked by git: .gitignore does not untrack it (git rm -r --cached megavibe-deliverables)" >&2
  fi
fi

# --- megavibe-deliverables/: the visible, gitignored home for what a session hands the user ---
# (STATUS.md with the live decisions; reports as clean Markdown/HTML). Existing files are never overwritten.
mkdir -p "$PROJECT/megavibe-deliverables"
for f in STATUS.md README.md; do
  if [ -f "$TEMPLATE_DIR/megavibe-deliverables/$f" ] && [ ! -e "$PROJECT/megavibe-deliverables/$f" ]; then
    atomic_install "$TEMPLATE_DIR/megavibe-deliverables/$f" "$PROJECT/megavibe-deliverables/$f"
    echo "  created: megavibe-deliverables/$f"
  fi
done

# .gitkeep files for empty dirs
touch "$PROJECT/.agent/RESEARCH/.gitkeep"
touch "$PROJECT/.agent/ASSETS/.gitkeep"
touch "$PROJECT/.agent/PLANS/.gitkeep"
touch "$PROJECT/.agent/LOGS/.gitkeep"
touch "$PROJECT/.agent/sessions/.gitkeep"

# --- Make hooks executable + clear macOS quarantine (handles git clone / curl|bash) ---
chmod +x "$PROJECT/.claude/hooks/"*.sh 2>/dev/null || true
# macOS quarantine xattr blocks execution of downloaded scripts
xattr -rd com.apple.quarantine "$PROJECT/.claude/hooks/" 2>/dev/null || true

# --- One-time poma-memory index heal (purge stale / cross-project-contaminated db) ---
# Older installs could leave .agent/.poma-memory.db indexed against a prior checkout,
# or polluted by a parent-dir `poma-memory index` that swept sibling sub-projects into
# one db. `poma-memory index` is additive (mtime-gated) with no --rebuild flag, so that
# bad data never clears itself. Run ONCE per project (marker-gated) to delete the db and
# rebuild it scoped to THIS .agent/ only — never a parent dir (that caused the pollution).
# Safe: marker-gated (idempotent), no-op without poma-memory, never aborts init.
HEAL_MARKER="$PROJECT/.agent/LOGS/.poma-heal-v1"
# MEGAVIBE_INIT_SKIP_HEAL=1: the launcher's sync of the personal
# assistant's folder sets it, because that session may be live and reading the db.
if [ "${MEGAVIBE_INIT_SKIP_HEAL:-0}" != 1 ] && command -v poma-memory &>/dev/null && [ ! -f "$HEAL_MARKER" ]; then
  echo "  healing poma-memory index (one-time clean rebuild)..."
  mkdir -p "$PROJECT/.agent/LOGS"
  DB="$PROJECT/.agent/.poma-memory.db"
  BAK="${DB}.heal-bak"
  # Move the (possibly contaminated) db aside rather than deleting outright, so a
  # failed reindex leaves a stale-but-functional index instead of an empty one.
  rm -f "$BAK"
  if [ -f "$DB" ]; then mv "$DB" "$BAK"; fi
  rm -f "${DB}-shm" "${DB}-wal"
  if ( cd "$PROJECT" && poma-memory index .agent/ >/dev/null 2>&1 ); then
    rm -f "$BAK"
    echo "v1 healed $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$HEAL_MARKER" 2>/dev/null || true
    echo "  healed: .agent/.poma-memory.db (clean per-project rebuild)"
  else
    # Reindex failed (missing deps, transient SQLite lock, OOM). Restore the prior
    # index so search keeps working; leave the marker absent so init retries later.
    rm -f "$DB" "${DB}-shm" "${DB}-wal"
    if [ -f "$BAK" ]; then mv "$BAK" "$DB"; fi
    echo "  note: poma-memory reindex failed — kept prior index. Retry: (cd $PROJECT && poma-memory index .agent/)" >&2
  fi
fi

# --- Trust this directory in Gemini CLI (if installed) ---
# Gemini CLI's trust gate refuses @file references in untrusted dirs, which
# silently degrades Gemini MCP quality. Trust is per-folder (TRUST_FOLDER),
# matching Claude Code's per-dir trust model. Skip silently if Gemini isn't
# installed (no ~/.gemini directory) — don't presume installation.
if [ -d "$HOME/.gemini" ] && command -v jq &>/dev/null; then
  GEMINI_TRUST="$HOME/.gemini/trustedFolders.json"
  ABS_TARGET="$(cd "$PROJECT" && pwd -P)"
  [ -f "$GEMINI_TRUST" ] || echo '{}' > "$GEMINI_TRUST"
  if jq -e --arg p "$ABS_TARGET" 'has($p)' "$GEMINI_TRUST" >/dev/null; then
    echo "  skip: Gemini CLI already trusts $ABS_TARGET"
  else
    tmp="$(mktemp)"
    jq --arg p "$ABS_TARGET" '. + {($p): "TRUST_FOLDER"}' "$GEMINI_TRUST" > "$tmp"
    # atomic_install, not a bare mv: onto a read-only trustedFolders.json mv
    # asks "override ...?" on a terminal, and "n" kept the file while this
    # said "trusted".
    if atomic_install "$tmp" "$GEMINI_TRUST"; then
      echo "  trusted: $ABS_TARGET in ~/.gemini/trustedFolders.json"
    else
      echo "  warn: could not write $GEMINI_TRUST (read-only?) — Gemini CLI does not trust $ABS_TARGET yet"
    fi
    rm -f "$tmp"
  fi
fi

echo ""
# Record file checksums after installation. Command ownership was established
# before publishing settings, so a retry need not wait for this final step.
if [ -f "$SCRIPT_DIR/scripts/project-files.py" ] && command -v python3 >/dev/null 2>&1; then
  python3 "$SCRIPT_DIR/scripts/project-files.py" record "$PROJECT"
fi

echo "Done. Megavibe is ready in: $PROJECT"
echo ""
echo "Next steps:"
echo "  cd $PROJECT && claude"
echo ""
