#!/bin/bash
# DO NOT use set -e — transient jq/grep failures must not produce "hook error" noise.
# Exit 2 = block the command; Exit 0 = allow; Exit 1 = "hook error" (bad).
# NOTE: no 'trap exit 0' here — this hook INTENTIONALLY exits 2 to block dangerous commands.
set -u

# Megavibe — block destructive Bash commands before execution
# Triggered by: PreToolUse (Bash)
# Exit 2 = block the command; Exit 0 = allow
# Note: this guard runs in ALL projects (safety is always good)

# Require jq — exit 0 (allow) if missing (don't block Claude over missing jq)
command -v jq &>/dev/null || exit 0

INPUT=$(cat)
# One jq call: the tool name on the first line, the command (which may span lines) after it.
_PARSED=$(echo "$INPUT" | jq -r '(.tool_name // ""), .tool_input.command' 2>/dev/null || echo "")
TOOL_NAME=${_PARSED%%$'\n'*}
COMMAND=${_PARSED#*$'\n'}
[ "$COMMAND" != "$_PARSED" ] || COMMAND=""
[ "$COMMAND" != null ] || COMMAND=""

# If we couldn't parse the command, allow it (don't block on parse errors)
[ -n "$COMMAND" ] || exit 0

# The Monitor tool runs shell commands under the same permission rules as Bash, so the ask
# rule for the Trash emptier prompts there too, with nothing watching for a parked session.
# Registered for Monitor for this one check only: the emptier is never run through Monitor.
if [ "$TOOL_NAME" = Monitor ]; then
  if printf '%s' "$COMMAND" | tr -d "\"'\\\\[]{},\n" | tr '[:upper:]' '[:lower:]' | grep -Eq 'trash-e[a-z*?]*\.s|trash-e[*?]|trash-empty($|[^.a-z])'; then
    echo "Blocked: the Monitor tool never runs ~/.megavibe/scripts/trash-empty.sh. Run it as a Bash command, typed exactly, only while the user is in the conversation to answer its approval prompt." >&2
    exit 2
  fi
  exit 0
fi

# A formatter at the end of a pipeline otherwise hides the check's status from
# the following destructive command. Keep this gate fork-free and before the
# slower Python parser. Mask quoted text so commit messages remain prose.
# Most commands fail the fork-free prefilter; only candidates pay one perl call.
_PIPE_TEXT=''
if [[ "$COMMAND" == *'|'* && ( "$COMMAND" == *push* || "$COMMAND" == *commit* || "$COMMAND" == *merge* ) ]] && command -v perl >/dev/null 2>&1; then
  # A backslash-newline continuation becomes two spaces (same length, so offsets map back to COMMAND);
  # quoted text becomes Q, not spaces, so a quoted path such as "$PWD" still leaves a token for the pattern.
  _PIPE_TEXT=$(printf '%s' "$COMMAND" | perl -0777 -pe 's/\\\n/  /g; s/\\.|'"'"'[^'"'"']*'"'"'|"(?:\\.|[^"\\])*"/"Q" x length($&)/gse' 2>/dev/null) || _PIPE_TEXT=''
  # A newline ends a command, as ';' does.
  _PIPE_TEXT=${_PIPE_TEXT//$'\n'/;}
fi
# Only an && after the formatter counts: after ; the destructive command does not depend on the pipeline.
# The pipe is a single | (not ||): the character before it must not be a pipe.
_PIPE_DANGER='(^|[;])[[:space:]]*[^;]*[^|]\|&?[[:space:]]*(tail|head|grep|sed|awk|cut|sort|uniq|wc|tee|jq|rg|tr|cat)([[:space:]][^;|]*)?[[:space:]]*\&\&[[:space:]]*(cd[[:space:]]+[^;&|]*\&\&[[:space:]]*)*(git[[:space:]]+(-C[[:space:]]+[^[:space:];&|]+[[:space:]]+)?(push|commit)|gh[[:space:]]+pr[[:space:]]+merge)([[:space:];&|]|$)'
# A pipefail set in the same segment or an earlier one; a newline, { or ( may start that segment too.
_PIPEFAIL='(^|[;&{(])[[:space:]]*set[[:space:]]+[^;|&]*-[a-zA-Z]*o[[:space:]]*pipefail'
if [[ "$_PIPE_TEXT" == *'|'* && "$_PIPE_TEXT" =~ $_PIPE_DANGER ]]; then
  _m=${BASH_REMATCH[0]}
  # Only a pipefail set before the pipeline counts (same segment or earlier).
  _pre="${_PIPE_TEXT%%"$_m"*}${_m%%|*}"
  if [[ ! "$_pre" =~ $_PIPEFAIL ]]; then
    # An explicit PIPESTATUS check between the formatter and git is the status check itself.
    _mpipe=${_m%%|*}
    _between=${COMMAND:${#_pre}:$(( ${#_m} - ${#_mpipe} ))}
    # Every push, commit or merge in the && chain after the formatter must be a dry run to pass
    # (--dry-run; for push also -n, alone or in a short-option cluster; commit -n skips hooks).
    _chain=${_PIPE_TEXT#*"$_mpipe"}; _chain=${_chain#*|}; _chain=${_chain%%;*}
    _live=0; _cmd=''
    while [ -n "$_chain" ]; do
      _cmd=${_chain%%&&*}
      if [ "$_cmd" = "$_chain" ]; then _chain=''; else _chain=${_chain#*&&}; fi
      if [[ " $_cmd " =~ [[:space:]]gh[[:space:]]+pr[[:space:]]+merge[[:space:]] ]]; then _live=1; break; fi
      if [[ " $_cmd " =~ [[:space:]]git([[:space:]].*)?[[:space:]](push|commit)[[:space:]] ]]; then
        _verb=${BASH_REMATCH[2]}
        if [[ " $_cmd " == *" --dry-run "* ]]; then continue; fi
        if [ "$_verb" = push ] && [[ " $_cmd " =~ [[:space:]]-[a-zA-Z]*n[a-zA-Z]*[[:space:]] ]]; then continue; fi
        _live=1; break
      fi
    done
    if [[ "$_between" != *PIPESTATUS* && $_live = 1 ]]; then
      echo 'Blocked: capture the status first (check; rc=$?), or set -o pipefail;' >&2
      exit 2
    fi
  fi
fi

# Recursive/forced rm targeting root, home, or cwd — INCLUDING glob forms.
#
# Three tests ANDed: is rm invoked, does it carry a destructive flag, is the target
# a bare top-level path or top-level glob. Splitting them is what lets scoped deletes
# through (./build/*, /tmp/x, *.log) while still catching the top-level globs that an
# earlier single-regex version allowed straight past it.
#
# Evaluated PER COMMAND SEGMENT, not against the whole string. Applied globally, the
# three tests combine across unrelated fragments of a long command line — a heredoc
# that merely mentions rm in one line and a glob in another would trip all three and
# block a completely safe command.
# rmtrash too: moving / or ~ into the Trash is not a recoverable mistake either.
_RM_INVOKED='(^|[[:space:]])(rm|rmtrash)([[:space:]]+-{1,2}[[:alnum:]-]+)*[[:space:]]'
_RM_DESTRUCTIVE_FLAG='[[:space:]]-{1,2}[[:alnum:]]*[rRf]'
_RM_TOPLEVEL_TARGET='(^|[[:space:]])(\*|\.|\.\*|\.\/\*?|\/\*?|~\/?\*?|\$HOME\/?\*?|\.\[[^]]*\]\*?)([[:space:]]|$)'

# tr (not sed) for the split: BSD/macOS sed does not expand \n in the replacement.
# ; | & and newline all become segment boundaries; && and || yield an empty segment.
while IFS= read -r _seg; do
  [ -n "$_seg" ] || continue
  # Every match below contains literal rm; avoid one grep process per read-only segment.
  [[ "$_seg" == *rm* ]] || continue
  # pad with a trailing space so end-of-segment behaves like a word boundary
  _seg="$_seg "
  if printf '%s' "$_seg" | grep -Eq "$_RM_INVOKED" \
     && printf '%s' "$_seg" | grep -Eq "$_RM_DESTRUCTIVE_FLAG" \
     && printf '%s' "$_seg" | grep -Eq "$_RM_TOPLEVEL_TARGET"; then
    echo "Blocked: recursive rm targeting root/home/cwd or a top-level glob. Use an explicit scoped path." >&2
    exit 2
  fi
done <<EOF
$(printf '%s' "$COMMAND" | tr ';|&' '\n\n\n')
EOF

# ---------------------------------------------------------------------------
# Emptying, or deleting from, the Trash.
#
# rm-to-trash.sh makes the Trash the ONLY undo for every delete an agent performs;
# emptying it destroys that undo for everything at once, including files nobody
# looked at (an agent "freeing space" did exactly this on 2026-09-30). No escape
# hatch for an agent: a human empties it in Finder, or answers the permission prompt
# in front of ~/.megavibe/scripts/trash-empty.sh (the gate just below). Reads (ls, du),
# restoring one file with mv, and text that merely mentions these words (commit
# messages, grep patterns, PR bodies) are untouched.
#
# Parsed with shlex like the kubectl guard below, for the same reason: regexes over
# shell text were defeated by (rm ...), { rm; }, then/do, env VAR=x rm, sudo -u root
# rm, multi-line osascript scripts and quoting tricks, and blocked commit messages.
# The parser splits commands and pipelines, finds the command word past keywords,
# assignments and wrappers, recurses into bash -c / eval, tracks variables and cd
# pointed at the Trash, and treats Finder `empty`, trash --empty, rm/unlink/find
# -delete/rsync --delete/mv-of-the-directory and interpreter one-liners on the Trash
# as blocked.
#
# Relevance gate first: hooks fire on every tool call, so python only starts when the
# text mentions the Trash or osascript (quotes and [] stripped, so `."Trash` and
# `.[T]rash` still trip it). Without python3, or if it fails, a crude regex applies.
#
# HACK: it reads command text and allows what it does not recognise, so it is a
# net with holes, not a wall. Known gaps: a script FILE that empties the Trash; a
# path assembled at runtime or obfuscated (T=~/.Tr; T=${T}ash, ~/.Tras*,
# ~/.Tr$'a'sh); tar/zip variants, ssh, shell functions and other exotic deleters; a
# wrapper that the per-group "deleting verb next to a Trash path" rule misses.
# Known over-blocks: prose inside a heredoc that feeds a shell or interpreter,
# `find ~/.Trash -exec mv` restores, grep of the word rm next to a Trash path.
# Every review round on this block found a new bypass or over-block, so do not read
# a clean regression corpus as proof. Upgrade path: a filesystem-level guard.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# The Trash greenlight script: ~/.megavibe/scripts/trash-empty.sh.
#
# It is the one deleting path. What gates it is Claude Code's permission prompt (setup.sh
# installs `permissions.ask` rules; an ask rule is honoured under bypassPermissions and is
# forwarded to the phone). What keeps that gate from being walked around is the script
# itself: it runs only when the Claude Code shell above it was asked for exactly
# `~/.megavibe/scripts/trash-empty.sh [--all]` (README, "Trash greenlight"). A spelling that
# reaches the file without the ask rules matching (a glob, a symlinked directory, a variable,
# `cd` first) is therefore harmless: the script exits 5 before it touches anything.
#
# This block is only the first net, so the agent gets a clear message here instead of a
# refusal later, and only the reviewed spelling reaches the prompt:
#   - the exact command, alone in the call: exit 0 here (no permission decision is made; the
#     ask rule prompts next). It also keeps the crude no-python fallback below from refusing it;
#   - any other command whose text names the script (trash-empty, trash-em*, trash-e*; quotes,
#     backslashes, brackets, braces and newlines ignored, case ignored): blocked;
#   - a home-anchored path whose first part is a glob that could complete to .megavibe and
#     that goes on below it (~/.m*/scripts/x, ~/.meg?vibe/x): blocked; a plain `ls -d ~/.m*` passes;
#   - osascript, launchctl, crontab or a new Terminal window that mentions ~/.megavibe or the
#     script: blocked (they start a process outside Claude Code's process tree; the script
#     refuses those anyway). `launchctl list | grep com.megavibe` is not a mention.
# HACK: a net, not a wall. Known holes: a name assembled from pieces the text never shows
# together, a script FILE that calls it; the script itself is the lock for both.
# Known over-blocks: any Bash text that names the script is refused, including `git add
# scripts/trash-empty.sh`, `bash -n`, `grep`, `cat` and a commit message that mentions it; use
# the Read and Grep tools, `git add scripts/` (the directory), a loop over the directory for
# lint, `git commit -F file`.
# ---------------------------------------------------------------------------
_TE=$(printf '%s' "$COMMAND" | tr -d "\"'\\\\[]{},\n" | tr '[:upper:]' '[:lower:]')
_TE_RAW=$(printf '%s' "$COMMAND" | tr '[:upper:]' '[:lower:]')
case "$_TE|$_TE_RAW" in
  *trash-e*|*/.m*|*launchctl*|*osascript*|*osacompile*|*crontab*|*terminal*|*iterm*)
    _TE_EXACT='^[[:space:]]*~/\.megavibe/scripts/trash-empty\.sh( --all)?[[:space:]]*$'
    if [[ $COMMAND =~ $_TE_EXACT ]]; then
      # The approval prompt waits for an answer with no timeout: asked while nobody is
      # there, it parks the whole session until someone returns. Refuse before the
      # prompt instead (scripts/attendance.py; unknown keeps the prompt).
      _TE_ATT="${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/attendance.py"
      if [ -f "$_TE_ATT" ] && command -v python3 >/dev/null 2>&1; then
        _TE_AWAY=$(printf '%s' "$INPUT" | python3 "$_TE_ATT" 2>/dev/null)
        if [ $? = 1 ]; then
          echo "Blocked: nobody is attending to answer the approval prompt for ~/.megavibe/scripts/trash-empty.sh (${_TE_AWAY:-not attended}). A prompt nobody answers parks this session until someone returns. Do not retry: record that the Trash needs emptying (an open decision for the user, with sizes from trash-review.py status) and continue with other work; offer the command again when the user is back in this conversation." >&2
          exit 2
        fi
      fi
      exit 0
    fi
    _TE_WHY=""
    if printf '%s' "$_TE" | grep -Eq 'trash-e(m|[*?]|[^a-z0-9]|$)'; then
      _TE_WHY="names trash-empty.sh"
    elif printf '%s' "$_TE_RAW" | grep -Eq '(^|[[:space:]=:("'"'"'])(~|\$\{?home\}?|/users/[^[:space:]/]+)/\.(m|me|meg|mega|megav|megavi|megavib)[*?][^[:space:]]*/'; then
      _TE_WHY="has a path whose first part is a glob that could expand to ~/.megavibe"
    elif printf '%s' "$_TE_RAW" | grep -Eq '(osascript|osacompile|launchctl|crontab|(^|[[:space:];&|(])open[[:space:]].*(terminal|iterm))' \
         && printf '%s' "$_TE_RAW" | grep -Eq '[/~]\.megavibe|trash-e'; then
      _TE_WHY="starts a process outside Claude Code that mentions ~/.megavibe or trash-empty.sh"
    fi
    if [ -n "$_TE_WHY" ]; then
      echo "Blocked: this command $_TE_WHY. ~/.megavibe/scripts/trash-empty.sh may only be run exactly as typed, alone in the call, so Claude Code asks the user first. To read it use the Read tool; to name it in a commit message use git commit -F." >&2
      exit 2
    fi
    ;;
esac

# A PermissionRequest hook is run by Claude Code instead of asking the user, and can answer Yes: it
# would answer the prompt in front of trash-empty.sh without the human. block-permission-hooks.sh
# refuses the Write/Edit route; this is the Bash route (jq, a redirect, sed -i) as a text rule.
# Over-block: any Bash text that mentions PermissionRequest next to a settings or hooks file, even
# to read it (use the Read and Grep tools). Not covered: an interpreter that assembles the name.
case "$_TE_RAW" in
  *permissionrequest*)
    case "$_TE_RAW" in
      *settings*|*hooks.json*|*/.claude/*)
        echo "Blocked: this command mentions PermissionRequest next to a Claude Code settings or hooks file. A PermissionRequest hook answers permission prompts for the user (including the one in front of ~/.megavibe/scripts/trash-empty.sh), so it is not something to write on the user's behalf; to read one use the Read or Grep tool." >&2
        exit 2 ;;
    esac ;;
esac

_TRASH_CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null || true)
_TRASH_CMD=$(printf '%s' "$COMMAND" | tr -d "\"'\\\\[]" | tr '[:upper:]' '[:lower:]')
_CHECK_TRASH=0
case "$_TRASH_CMD $(printf '%s' "$_TRASH_CWD" | tr '[:upper:]' '[:lower:]')" in
  *trash*|*osascript*|*osacompile*) _CHECK_TRASH=1 ;;
esac

_LAUNCH=''
if [[ -n "${CLAUDE_PROJECT_DIR:-}" && "${MEGAVIBE_ALLOW_REMOVE_LAUNCH:-}" != 1 ]]; then
  case "$_TRASH_CMD" in
    *worktree*remove*)
      _LAUNCH=$(CDPATH= cd -P -- "$CLAUDE_PROJECT_DIR" 2>/dev/null && pwd -P) || _LAUNCH='' ;;
  esac
fi

if [[ "$_CHECK_TRASH" == 1 || -n "$_LAUNCH" ]]; then
    _TV=""
    if command -v python3 &>/dev/null; then
      read -r -d '' _TRASH_PY <<'PY' || true
import os, re, shlex, subprocess, sys

CMD = os.environ.get("TR_CMD", "").replace("\\\n", "")
TR = re.compile(r"\.Trash(es)?(?![A-Za-z0-9_.-])", re.I)
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
KW = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "fi", "done", "esac", "time"}
# wrapper -> options that consume the next token
WRAP = {
    "sudo": {"-u", "-g", "-C", "-U", "-h", "-p", "-r", "-t", "-D", "-R"},
    "doas": {"-u", "-C"}, "env": {"-u", "-S", "-C", "-P"}, "command": set(), "nohup": set(), "time": set(),
    "nice": {"-n"}, "xargs": {"-I", "-J", "-L", "-P", "-n", "-E", "-R", "-S", "-d", "-s", "-a"}, "exec": {"-a"}, "builtin": set(),
    "stdbuf": set(), "ionice": {"-c", "-n"}, "caffeinate": {"-t"}, "parallel": {"-j", "-S"},
    "timeout": {"-s", "-k"}, "gtimeout": {"-s", "-k"}, "flock": {"-w", "-E"}, "arch": {"-arch"}, "watch": {"-n", "-d"}, "chronic": set(), "ssh-agent": set(),
    "uv": set(), "npx": set(), "bunx": set(), "poetry": set(), "bundle": set(), "pipx": set(), "pnpm": set(), "yarn": set(), "npm": set(),
}
SHELLS = {"sh", "bash", "zsh", "dash", "ksh"}
VERBS = {"rm", "rmtrash", "srm", "shred", "unlink", "rmdir", "truncate", "tee", "dd", "rimraf"}
SUBCMD = {"run", "exec", "dlx", "x"}
CLOBBER = {"cp", "ditto", "install", "mv"}
INTERP = re.compile(r"^(python[0-9.]*|node|nodejs|ruby|perl|php|deno|bun|lua|awk|gawk|swift|pwsh)$")
CODE_DEL = re.compile(r"unlink|rmtree|rmSync|\.rm\(|rm_rf|rimraf|rmdir|os\.remove|\.remove\(|File\.delete|remove_entry|Files\.delete|FileUtils|rm_r|remove_tree|os\.system|system\(|subprocess|Popen|(^|[^A-Za-z0-9_./-])rm(?=[\s'\",\]])|emptyDir|trashItem|removeItem|shutil\.move|os\.replace|os\.rename", re.I)
PH = {";": "\x01a", "&": "\x01b", "|": "\x01c", "(": "\x01d", ")": "\x01e", "<": "\x01f", ">": "\x01g"}
UNPH = {v: k for k, v in PH.items()}


def rs(a):
    return re.sub("\x01[a-g]", lambda m: UNPH[m.group(0)], a)


REDIR = {">", ">>", ">|", ">&", "<", "<<", "<<<", "<&", "<<-"}
PUNCT = re.compile(r";;|&&|\|\||\|&|>>|>\||<<<|<<-|<<|<&|>&|[;&|()<>]")


def nl_split(s, newline=";"):
    """Newlines outside quotes separate commands; comments end at the newline; quoted text is untouched."""
    out, q, i, n = [], None, 0, len(s)
    while i < n:
        c = s[i]
        if c == "\\" and q != "'" and i + 1 < n:
            d = s[i + 1]
            out.append(c + (PH[d] if d in PH else d)); i += 2; continue
        if q:
            if c == q: q = None
            out.append(PH.get(c, c) if c != q and q is not None else c)
        elif c in "'\"":
            q = c; out.append(c)
        elif c == "#" and (i == 0 or s[i - 1] in " \t\n;&|()"):
            while i < n and s[i] != "\n": i += 1
            continue
        elif c == "\n":
            out.append(" " + newline + " ")
        else:
            out.append(c)
        i += 1
    return "".join(out)


def strip_heredocs(s):
    lines, out, i = s.split("\n"), [], 0
    while i < len(lines):
        ln = lines[i]; out.append(ln); i += 1
        m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", ln)
        if m and not re.search(r"(^|[^A-Za-z0-9_.-])(ba|z|k|da)?sh(\s|$)|python|node|ruby|perl|osascript|osacompile|awk|swift|php|deno|bun|lua|eval|xargs", ln[:m.start()]):
            while i < len(lines) and lines[i].strip() != m.group(2): i += 1
    return "\n".join(out)


def subst_bodies(s):
    out, q, i, n = [], None, 0, len(s)
    while i < n:
        c = s[i]
        if c == "\\": i += 2; continue
        if q == "'":
            if c == "'": q = None
        elif c in "'\"" and (q is None or c == q): q = None if q else c
        elif c == "$" and s[i + 1:i + 2] == "(":
            d, j = 1, i + 2
            while j < n and d:
                d += (s[j] == "(") - (s[j] == ")"); j += 1
            out.append(s[i + 2:j - 1]); i = j; continue
        elif c == "`":
            j = s.find("`", i + 1)
            if j > i: out.append(s[i + 1:j]); i = j
        i += 1
    return out


def tokens(s, newline=";"):
    lx = shlex.shlex(nl_split(strip_heredocs(s), newline), posix=True, punctuation_chars=True)
    lx.whitespace_split = True
    lx.commenters = ""
    out = []
    for t in lx:
        if t and all(ch in ";&|()<>" for ch in t): out.extend(PUNCT.findall(t) or [t])
        else: out.append(t)
    return out


def pipelines(toks):
    groups, pipe, cur = [], [], []
    for t in toks:
        if t and all(ch in ";&|()" for ch in t):
            if cur: pipe.append(cur); cur = []
            if t in ("(", ")"): pipe.append([t])
            if t not in ("|", "|&", "(", ")"):
                if pipe: groups.append(pipe); pipe = []
        else:
            cur.append(t)
    if cur: pipe.append(cur)
    if pipe: groups.append(pipe)
    return groups


def strip_redirs(t):
    out, i = [], 0
    while i < len(t):
        if t[i] in REDIR: i += 2; continue
        if t[i].isdigit() and i + 1 < len(t) and t[i + 1] in REDIR: i += 3; continue
        out.append(t[i]); i += 1
    return out


def resolve(t, skip_lookups=False):
    i, via = 0, False
    while i < len(t):
        w = t[i]; b = os.path.basename(w)
        if w in KW or ASSIGN.match(w):
            i += 1; continue
        if b in WRAP:
            via = via or b in ("xargs", "parallel")
            i += 1
            posn = 1 if b in ("timeout", "gtimeout", "flock") else 0
            while i < len(t) and (t[i].startswith("-") or ASSIGN.match(t[i]) or (b in ("uv", "poetry", "bundle", "pipx", "pnpm", "yarn", "npm") and t[i] in SUBCMD)):
                if skip_lookups and b == "command" and re.match(r"^-[A-Za-z]*[vV]", t[i]):
                    return None, via
                i += 2 if t[i] in WRAP[b] else 1
            i += posn
            continue
        return i, via
    return None, via


def positionals(args):
    out, skip = [], False
    for a in args:
        if skip: skip = False; continue
        if a in ("--exclude", "--include", "--filter", "-e", "--rsh"): skip = True; continue
        if a.startswith("-"): continue
        out.append(a)
    return out


ABS = re.compile(r"^(/|~(?!\+)|\$(?!\{?PWD)[A-Za-z_{])")
READERS = {"grep", "egrep", "fgrep", "rg", "ag", "echo", "printf", "cat", "man", "which", "type", "whatis", "less", "more", "head", "tail", "wc", "ls", "file", "stat", "open", "git", "gh", "brew", "sed", "awk", "diff", "cmp"}
DEL_TOK = {"rm", "rmtrash", "srm", "shred", "unlink", "rmdir", "rimraf", "grm"}


def all_abs(args):
    p = [a for a in args if not a.startswith("-")]
    return bool(p) and all(ABS.match(a) for a in p)


def analyse(s, st, depth=0):
    if depth > 4: return False
    for body in subst_bodies(strip_heredocs(s)):
        if analyse(body, st, depth + 1): return True
    for pipe in pipelines(tokens(s)):
        pipe_trash = any(c and c[-1] == "<" for c in pipe) and any(TR.search(re.sub(r"[\[\]]", "", x)) for c in pipe for x in c)
        for raw in pipe:
            if raw == ["("]: st["stack"].append(st["cwd"]); continue
            if raw == [")"]:
                if st["stack"]: st["cwd"] = st["stack"].pop()
                continue
            def tr(a):
                n = re.sub(r"[\[\]]", "", a)
                if TR.search(n): return True
                if "@" in st["vars"] and re.search(r"\$[@*]|\$\{[@*]\}", a): return True
                return any(m.group(1) in st["vars"] for m in re.finditer(r"\$\{?(\w+)", a))
            # redirects into the Trash; input redirects are reads
            for k, a in enumerate(raw[:-1]):
                if a in (">", ">>", ">|", ">&") and tr(raw[k + 1]): return True
            t = strip_redirs(raw)
            targs, prev, prev2 = [], None, None
            for a in t:
                excl = prev in ("--exclude", "-E") or (prev in ("-path", "-ipath", "-wholename", "-iwholename", "-regex", "-name", "-iname") and prev2 in ("-not", "!"))
                if not a.startswith("--exclude") and not a.startswith("if=") and not excl and tr(a): targs.append(a)
                prev2, prev = prev, a
            if st["subst"] and targs: return True
            st["subst"] = False
            if targs: pipe_trash = True
            for a in t:
                m = ASSIGN.match(a)
                if m:
                    subst_val = (a.endswith("$") or "`" in a) and targs
                    (st["vars"].add if (tr(a[m.end():]) or subst_val) else st["vars"].discard)(a[:m.end() - 1])
                    if a.endswith("$"): st["pa"] = a[:m.end() - 1]
            if st["pa"] and targs: st["vars"].add(st["pa"])
            if not (t and ASSIGN.match(t[-1]) and t[-1].endswith("$")): st["pa"] = ""
            if t[:1] == ["for"] and "in" in t[:4] and len(t) > 3 and any(tr(a) for a in t[3:]): st["vars"].add(t[1])
            i, via = resolve(t)
            if i is None: continue
            w = os.path.basename(t[i]); args = t[i + 1:]
            if targs and (w.startswith("$") or w.startswith("-")): return True
            if w in ("cd", "pushd", "popd"):
                dest = [a for a in args if not a.startswith("-")]
                if args[:1] == ["-"]: st["cwd"] = False
                elif any(tr(a) for a in dest): st["cwd"] = True
                elif w == "popd": st["cwd"] = False
                elif dest and dest[0] not in (".", "./") and not (st["cwd"] and not ABS.match(dest[0]) and not dest[0].startswith("..")): st["cwd"] = False
            if w in SHELLS or INTERP.match(w):
                idx = pipe.index(raw)
                has_script = any(not a.startswith("-") for a in args)
                cands = ([] if has_script else [x for c in pipe[:idx] for x in c]) + [raw[k + 1] for k, x in enumerate(raw[:-1]) if x == "<<<"]
                for c in cands:
                    c = rs(c)
                    if not TR.search(c): continue
                    if w in SHELLS and analyse(c, dict(st, vars=set(st["vars"]), stack=[]), depth + 1): return True
                    if INTERP.match(w) and CODE_DEL.search(c): return True
            if w in SHELLS:
                for k, a in enumerate(args[:-1]):
                    if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a):
                        sub = {**st, "vars": set(st["vars"]), "stack": [], "cwd": st["cwd"] or (via and pipe_trash)}
                        for x, pa in enumerate(args[k + 2:]):
                            if tr(pa): sub["vars"].add(str(x))
                        if analyse(rs(args[k + 1]), sub, depth + 1): return True
                        st["osa"] += sub["osa"]; st["interp"] = st["interp"] or sub["interp"]
                        break
            if w == "eval" and analyse(rs(" ".join(args)), dict(st, vars=set(st["vars"]), stack=[]), depth + 1): return True
            if w == "set" and args[:1] == ["--"] and any(tr(a) for a in args[1:]): st["vars"].add("@")
            if w == "read" and (pipe_trash or (re.search(r"<\s*\(", CMD) and TR.search(re.sub(r"[\[\]]", "", CMD)))):
                for a in args:
                    if not a.startswith("-"): st["vars"].add(a)
            if w in ("osascript", "osacompile"):
                # only this command, what feeds it and its heredoc count as Finder script text
                ofeed = " ".join(" ".join(x) for x in pipe[:pipe.index(raw) + 1])
                st["osa"] = st["osa"] + " " + ofeed + (" " + s[s.find("<<"):] if "<<" in raw else "")
            if w == "git" and args[:1] == ["clean"] and targs: return True
            if w == "shortcuts" and any(re.search(r"empty", a, re.I) for a in args): return True
            if w == "ssh" and any(TR.search(re.sub(r"[\[\]]", "", a)) for a in args) and analyse(rs(args[-1]), dict(st, vars=set(st["vars"]), stack=[]), depth + 1): return True
            if w in ("trash-empty", "emptytrash", "empty-trash", "empty-trash-cli"): return True
            if w == "trash" and any(a == "--empty" or re.match(r"^-[a-z]*e[a-z]*$", a) or (re.match(r"^-[a-z]*s[a-z]*$", a) and "y" in a) for a in args): return True
            if w == "gio" and args[:1] == ["trash"] and "--empty" in args: return True
            rel = st["cwd"] and not all_abs(args)
            if w in VERBS:
                if targs or rel or (via and pipe_trash): return True
                if any(a.endswith("$") or "`" in a for a in args): st["subst"] = True
            if w in ("find", "gfind"):
                lead, skip, take = [], False, False
                for a in args:
                    if skip: skip = False; continue
                    if a in ("-H", "-L", "-P", "-O1", "-O2", "-O3", "-E", "-X", "-x", "-s"): continue
                    if a == "-D": skip = True; continue
                    if a == "-f": take = True; continue
                    if take: lead.append(a); take = False; continue
                    if a.startswith("-") or a.startswith("\x01") or a == "!": break
                    lead.append(a)
                ftr = any(tr(a) for a in lead)
            if w in ("find", "gfind"):
                for k, a in enumerate(args[1:], 1):
                    if args[k - 1] in ("-path", "-ipath", "-wholename", "-iwholename", "-regex") and tr(a) and (k < 2 or args[k - 2] not in ("-not", "!")) \
                            and "-prune" not in args and ("-delete" in args or "-exec" in args or "-execdir" in args): return True
            if w in ("find", "gfind") and (ftr or rel):
                for k, a in enumerate(args):
                    if a == "-delete": return True
                    if a in ("-exec", "-execdir", "-ok", "-okdir"):
                        seq = []
                        for y in args[k + 1:]:
                            if y in ("\x01a", "+"): break
                            seq.append(y)
                        j, _ = resolve(seq)
                        if j is not None:
                            b = os.path.basename(seq[j])
                            if INTERP.match(b) and any(CODE_DEL.search(rs(y)) for y in seq): return True
                            if b == "dd":
                                if any(y.startswith("of={}") for y in seq): return True
                            elif b == "tee":
                                if "{}" in seq: return True
                            elif b in VERBS or b == "mv": return True
                            if b in SHELLS:
                                sub = {"vars": set(st["vars"]), "cwd": True, "interp": False, "osa": "", "subst": False, "stack": [], "pa": ""}
                                for x, y in enumerate(seq[j + 1:-1]):
                                    if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", y) and analyse(rs(seq[j + 2 + x]), sub, depth + 1): return True
            if w == "rsync" and not ("--dry-run" in args or any(re.match(r"^-[A-Za-z]*n[A-Za-z]*$", a) for a in args)):
                pos = positionals(args)
                rel_ = lambda a: st["cwd"] and not ABS.match(a)
                if any(a.startswith("--remove-source") for a in args) and any(tr(a) or rel_(a) for a in pos[:-1]): return True
                if any(a.startswith("--del") for a in args) and pos and (tr(pos[-1]) or rel_(pos[-1])): return True
            if w == "mv":
                pos = positionals(args)
                if any(re.search(r"\.Trash(es)?/?$|\.Trash(es)?/.*[*?]", re.sub(r"[\[\]]", "", a), re.I) for a in pos[:-1]): return True
            if w in CLOBBER and "-n" not in args:
                pos = positionals(args)
                # a file NAMED inside the Trash is overwritten; the bare directory is where files are put
                if pos and re.search(r"\.Trash(es)?/[^/]+$", re.sub(r"[\[\]]", "", pos[-1]), re.I): return True
            if w == "cp" and "/dev/null" in args and targs: return True
            if INTERP.match(w):
                if (targs or st["cwd"] or (via and pipe_trash)) and any(CODE_DEL.search(rs(a)) for a in args): return True
                if "<<" in raw or "<<-" in raw:
                    hd = re.search(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?[^\n]*\n(.*?)\n[ \t]*\1[ \t]*(\n|$)", s, re.S)
                    if hd and TR.search(re.sub(r"[\[\]]", "", hd.group(2))) and CODE_DEL.search(hd.group(2)): return True
        if pipe_trash and "-prune" not in [x for c in pipe for x in c]:
            for c in pipe:
                cw, _ = resolve(strip_redirs(c))
                word = os.path.basename(c[cw]) if cw is not None else ""
                if word in READERS: continue
                if any(os.path.basename(x) in DEL_TOK or x == "--remove-files" for x in c): return True
    return False


def worktree_remove(args):
    value_options = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"}
    i = 0
    while i < len(args) and args[i].startswith("-"):
        i += 2 if args[i] in value_options else 1
    return args[i:i + 2] == ["worktree", "remove"]


def linked_worktree(launch):
    def git_path(flag):
        path = subprocess.check_output(
            ["git", "-C", launch, "rev-parse", flag], stderr=subprocess.DEVNULL
        ).rstrip(b"\n")
        return os.path.realpath(os.path.join(launch, os.fsdecode(path)))

    try:
        return git_path("--git-dir") != git_path("--git-common-dir")
    except (OSError, subprocess.CalledProcessError):
        return False


def removes_worktree():
    newline = "\x01n"
    toks = tokens(CMD, newline)
    for pipe in pipelines(";" if t == newline else t for t in toks):
        if len(pipe) != 1:
            continue
        words = strip_redirs(pipe[0])
        i, _ = resolve(words, skip_lookups=True)
        if (i is not None and os.path.basename(rs(words[i])) == "git"
                and worktree_remove(words[i + 1:])):
            return True
    return False


def osa_text(s):
    s = re.sub(r'"[^"]*"', " ", rs(s))
    if re.search(r"(?<![A-Za-z0-9_])(empty|secure\s*empty)(?![A-Za-z0-9_])|emptyTrash|fndremty|key code 51", s, re.I): return True
    return bool(re.search(r"(?<![A-Za-z0-9_])trash(?![A-Za-z0-9_])", s, re.I) and re.search(r"(?<![A-Za-z0-9_])(delete|remove|erase)(?![A-Za-z0-9_])", s, re.I))


launch = os.environ.get("GUARD_LAUNCH")
if launch:
    try:
        remove = removes_worktree()
    except ValueError:
        remove = False
    if remove and linked_worktree(launch):
        print("LAUNCH_GIT")
        sys.exit(0)
if os.environ.get("CHECK_TRASH") != "1":
    sys.exit(0)

try:
    st = {"vars": set(), "cwd": bool(TR.search(os.environ.get("TR_CWD", ""))), "interp": False, "osa": "", "subst": False, "stack": [], "pa": ""}
    bad = analyse(CMD, st)
    if not bad and st["osa"]:
        for m in re.finditer(r'do shell script\s+"((?:[^"\\]|\\.)*)"', rs(st["osa"])):
            if analyse(m.group(1).replace('\\"', '"'), dict(st, vars=set(st["vars"]), stack=[])): bad = True
    if not bad and st["osa"] and osa_text(st["osa"]): bad = True
    print("BLOCK" if bad else "OK")
except ValueError:
    # unbalanced quotes: cannot parse, so judge crudely and lean towards blocking
    bad = TR.search(CMD) and re.search(r"(^|[^A-Za-z0-9_-])(rm|rmtrash|srm|shred|unlink|rmdir|rmtree)([^A-Za-z0-9_-]|$)|-delete|--del", CMD)
    print("BLOCK" if bad or (re.search(r"osascript|osacompile", CMD) and osa_text(CMD)) else "OK")
PY
      _TV=$(TR_CMD="$COMMAND" TR_CWD="$_TRASH_CWD" GUARD_LAUNCH="$_LAUNCH" \
        CHECK_TRASH="$_CHECK_TRASH" python3 -c "$_TRASH_PY" 2>/dev/null)
    fi
    if [[ "$_TV" == LAUNCH_GIT ]]; then
      echo "Blocked: git worktree remove from a session launched in a linked worktree." >&2
      echo "Finish and exit this session, then remove the worktree from another session, or set MEGAVIBE_ALLOW_REMOVE_LAUNCH=1 in the harness environment." >&2
      exit 2
    fi
    if [[ "$_CHECK_TRASH" == 1 && -z "$_TV" ]]; then
      if printf '%s %s' "$_TRASH_CMD" "$(printf '%s' "$_TRASH_CWD" | tr '[:upper:]' '[:lower:]')" | grep -Eq '\.trash' \
         && printf '%s' "$_TRASH_CMD" | grep -Eq '(^|[^[:alnum:]_-])(rm|rmtrash|srm|shred|unlink|rmdir|rmtree|rimraf)([^[:alnum:]_-]|$)|-delete|--del'; then
        _TV=BLOCK
      elif printf '%s' "$_TRASH_CMD" | grep -Eqi 'osascript.*empty|emptytrash|trash-empty|trash[[:space:]]+(-e|--empty)|gio[[:space:]]+trash[[:space:]]+--empty'; then
        _TV=BLOCK
      fi
    fi
    if [ "$_TV" = "BLOCK" ]; then
      echo "Blocked: emptying or deleting from the Trash. It is the only undo for agent deletes. Ask the user to empty it themselves." >&2
      exit 2
    fi
fi

# force-push to the trunk branch
if echo "$COMMAND" | grep -Eqi 'git[[:space:]]+push[[:space:]]+.*--force.*[[:space:]]+(main|master)'; then
  echo "Blocked: force push to trunk" >&2
  exit 2
fi

# DROP TABLE / DROP DATABASE
if echo "$COMMAND" | grep -Eqi '(DROP[[:space:]]+(TABLE|DATABASE))'; then
  echo "Blocked: DROP TABLE/DATABASE" >&2
  exit 2
fi

# git reset --hard
if echo "$COMMAND" | grep -Eqi 'git[[:space:]]+reset[[:space:]]+--hard'; then
  echo "Blocked: git reset --hard" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# Cluster exec-class commands against a namespace that is not visibly non-prod.
#
# `kubectl exec` LOOKS like a read when all you want is an env var or a version
# string — it is not. It starts a process inside a live production container, in
# that container's cgroup. Where the cluster convention is
# request.mem == limit.mem (Guaranteed QoS, zero headroom by design), an extra
# interpreter can push the cgroup over its limit and the kernel kills the
# LARGEST process — the server, not your shell. `attach`, `cp`, `debug` and
# `port-forward` are the same class: they reach inside, or tunnel into, a
# running production workload.
#
# This is the one destructive class that gets mistaken for a read, which is why
# it is guarded and the obviously-mutating verbs (apply/patch/delete/scale/
# rollout) are not — nobody confuses those for reads, and blocking them would
# break ordinary operations.
#
# Parsed with Python's shlex, NOT with regexes. A regex first cut was defeated
# by every one of: `bash -c "kubectl exec …"`, `kube'ctl' exec`, a
# backslash-newline continuation between `kubectl` and `exec`, and
# `COLOR=#ff00aa kubectl exec …` (a `#` inside a word is not a comment). It also
# blocked `kubectl get pod exec` by scanning every word for the verb instead of
# parsing the subcommand. Shell is not a regular language; do not put a regex
# back here.
#
# FAIL-CLOSED: allowed only when the namespace/context visibly names a non-prod
# environment, matched COMPONENT-WISE (split on - _ . : /), never as a substring
# — `prodev`, `citadel`, `special-prod` and `my-device-prod` are production. Any
# component naming production (prod/prd/production/live) blocks outright, so
# `qa-mirror-of-prod` cannot slip through on its `qa`.
#
# A visibly local current-context (docker-desktop/minikube/kind/k3d/colima/…)
# read from KUBECONFIG allows everything, so ordinary local development against
# the `default` namespace is untouched.
#
# Escape hatch, because legitimate prod exec exists: MEGAVIBE_ALLOW_PROD_EXEC=1,
# set deliberately, per session, when a human has decided to go in. Extend the
# safe list with MEGAVIBE_NONPROD_PATTERN (space- or pipe-separated tokens).
#
# Read-only verbs (get/describe/logs/top/events/explain/version/config) are
# untouched — they answer almost every question exec gets reached for.
#
# Needs python3; without it the guard is skipped (same posture as rm-to-trash.sh:
# degrade to "no guard" rather than block a user's work over a missing tool).
# ---------------------------------------------------------------------------
case "$COMMAND" in
  *kube*|*oc\ *|*oc$'\t'*|*k\ *) _MAYBE_KUBE=1 ;;   # 'kube' also catches kube'ctl' / kubecolor
  *) _MAYBE_KUBE=0 ;;
esac
if [ "$_MAYBE_KUBE" = "1" ] && [ "${MEGAVIBE_ALLOW_PROD_EXEC:-0}" != "1" ] && command -v python3 &>/dev/null; then
  _VERDICT=$(printf '%s' "$COMMAND" | python3 -I -c '
import os, re, shlex, sys

RAW = sys.stdin.read().replace("\\\n", "")   # shell removes line continuations first
CMD = RAW.replace("\n", " ; ")                # a newline separates commands; shlex would eat it
# The same text without heredoc bodies (git commit -m "$(cat <<EOF ... EOF)" quotes examples), for
# the substitution check below. A delimiter line matches exactly (<<- strips leading tabs).

def in_arith(line, pos):
    # is pos inside a $(( ... )) on this line? (<< there is a shift, no heredoc)
    return any(m.start() < pos < m.end() for m in re.finditer(r"\$\(\(.*?\)\)", line))
def heredoc_openers(line):
    # (dash, delimiter) for each <<WORD on a line; a quoted delimiter is taken whole, spaces included;
    # a << inside $(( )) is a shift, no heredoc
    return [(m.group(1), m.group(3) if m.group(3) is not None else m.group(4))
            for m in re.finditer(r"(?<!<)<<(?!<)(-?)\s*(?:([\x27\"])(.*?)\2|\\?([^\s;|&<>()\x27\"]+))", line)
            if not in_arith(line, m.start())]
_out, _pend, _lines = [], [], RAW.split("\n")
_closes = lambda d, dash, k: any((x.lstrip("\t") if dash else x) == d for x in _lines[k + 1:])
for _k, _l in enumerate(_lines):
    if _pend:
        if (_l.lstrip("\t") if _pend[0][1] else _l) == _pend[0][0]: _pend.pop(0)
        continue
    _out.append(_l)
    # a heredoc only when a later line closes it ("a << b" in a string, $((1 << 3)) are none)
    _pend = [(d, bool(x)) for x, d in heredoc_openers(_l) if _closes(d, bool(x), _k)]
NOHD = "\n".join(_out)
EXEC_VERBS = {"exec", "attach", "cp", "debug", "port-forward", "rsh", "node-shell", "proxy"}
KUBE_BINS = {"kubectl", "kubecolor", "oc", "k"}
WRAPPERS = {"sudo", "env", "command", "nice", "time", "nohup", "stdbuf", "doas"}
SHELLS = {"sh", "bash", "zsh", "ksh", "dash"}
OPS = {";", "&&", "||", "|", "&", "\n"}

def toks(s):
    lx = shlex.shlex(s, posix=True, punctuation_chars=True)
    lx.whitespace_split = True
    lx.commenters = ""          # "#" is a comment only at word start; do not truncate
    try:
        return list(lx)
    except ValueError:
        return None             # unbalanced quotes -> caller decides, fail closed

def commands(tokens):
    cur = []
    for t in tokens:
        if t in OPS:
            if cur: yield cur
            cur = []
        else:
            cur.append(t)
    if cur: yield cur

NONPROD = set(re.split(r"[\s|]+", (os.environ.get("MEGAVIBE_NONPROD_PATTERN") or
    "dev development test tst testing staging stage qa uat sandbox sbx local localhost "
    "ci preview demo scratch tmp kind k3d k3s minikube colima orbstack docker-desktop "
    "rancher-desktop").strip()))
PROD = {"prod", "prd", "production", "live"}
LOCAL_CTX = {"docker-desktop", "minikube", "colima", "orbstack", "rancher-desktop",
             "kind", "k3d", "k3s", "microk8s", "local", "localhost"}

def parts(v):
    return [p for p in re.split(r"[-_.:/]+", v.strip().lower()) if p]

def nonprod(v):
    if not v: return False
    ps = parts(v)
    if any(p in PROD for p in ps): return False    # an explicit prod component wins
    return any(p in NONPROD for p in ps)

def local_context():
    raw = os.environ.get("KUBECONFIG") or os.path.expanduser("~/.kube/config")
    for cfg in raw.split(os.pathsep):
        try:
            with open(cfg) as fh:
                for line in fh:
                    if line.startswith("current-context:"):
                        v = line.split(":", 1)[1].strip().strip("\"\x27")
                        return v.lower() in LOCAL_CTX or any(p in LOCAL_CTX for p in parts(v))
        except OSError:
            continue
    return False

def flag_value(argv, names):
    for i, a in enumerate(argv):
        for n in names:
            if a == n and i + 1 < len(argv): return argv[i + 1]
            if a.startswith(n + "="):        return a.split("=", 1)[1]
    return None

VALUED = {"-n","--namespace","--context","--cluster","--kubeconfig","--user","--token",
          "--server","-s","--as","--as-group","--request-timeout","--cache-dir",
          "--client-key","--client-certificate","--certificate-authority","--tls-server-name"}

def subcommand(argv):
    """First non-flag token after the binary, skipping global flags and their values."""
    i = 1
    while i < len(argv):
        a = argv[i]
        if a.startswith("-"):
            i += 2 if a in VALUED else 1
            continue
        return a
    return None

def scan(argv, depth=0):
    if depth > 3 or not argv: return False
    i = 0
    while i < len(argv) and (re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[i])
                             or os.path.basename(argv[i]) in WRAPPERS
                             or (not XLEGACY and argv[i] in ("do", "then", "else", "elif", "if", "while", "until", "!", "{", "}"))):
        # The block message tells you to re-run with this prefix. The hook is a
        # separate process reading the Claude Code environment, so an inline
        # assignment would never reach it - honour it here or the documented
        # escape hatch is a door painted on a wall.
        if argv[i].startswith("MEGAVIBE_ALLOW_PROD_EXEC=") and argv[i].split("=", 1)[1] == "1":
            return False
        i += 1
    if i >= len(argv): return False
    argv = argv[i:]
    base = os.path.basename(argv[0])
    if base in SHELLS:                      # bash -c "kubectl exec …" -> recurse
        body = flag_value(argv, ["-c"])
        if not body: return False
        t = toks(body)
        if t is None: return True           # unparseable body -> fail closed
        return any(scan(c, depth + 1) for c in commands(t))
    if base not in KUBE_BINS: return False
    if "--help" in argv or "-h" in argv: return False    # reading the docs is not an exec
    verb = subcommand(argv)
    if verb == "run":                                    # only the interactive form is a shell-in
        if not any(f in argv for f in ("-it", "-ti", "-i", "--stdin", "--attach")): return False
    elif verb not in EXEC_VERBS:
        return False
    if nonprod(flag_value(argv, ["-n", "--namespace"])): return False
    if nonprod(flag_value(argv, ["--context"])): return False
    return True

WORD_RE = re.compile(r"[A-Za-z_!{]+")
CPOS_KW = ("then", "do", "else", "elif", "if", "while", "until", "!", "{")
def sub_end(s, j, d=0):
    # s[j] is the first character after "$(" / "<(" / ">(": the index just past the matching ")",
    # or None. Each $( ) is its own frame with its own quote state (a ")" or a quote inside a
    # nested "$( ... )" belongs to that frame); comments, ${ }, backticks and case arms are read
    # the way bash reads them, case/esac only in command position.
    n, q, depth, bedge, bbr, arms, cpos = len(s), None, 1, True, 0, 0, True
    if d > 50: return None
    while j < n:
        ch = s[j]
        if q == "\x27":
            if ch == "\x27": q = None
            j += 1; continue
        if ch == "\\": j += 2; bedge = False; continue
        if ch == "$" and s[j + 1:j + 2] == "(":
            k = sub_end(s, j + 2, d + 1)
            if k is None: return None
            j = k; bedge = False; cpos = False; continue
        if ch == "`":
            k = j + 1
            while k < n and s[k] != "`": k += 2 if s[k] == "\\" else 1
            if k >= n: return None
            j = k + 1; bedge = False; continue
        if q == "\x22":
            if ch == "\x22": q = None
            j += 1; continue
        if ch == "$" and s[j + 1:j + 2] == "{": bbr += 1; j += 2; bedge = False; continue
        if ch == "}" and bbr: bbr -= 1; j += 1; bedge = False; continue
        if ch == "#" and bedge and not bbr:              # a comment inside the body: to its newline
            while j < n and s[j] != "\n": j += 1
            continue
        if bedge and not ch.isspace():                  # a word starts: is it in command position?
            m = WORD_RE.match(s, j); w = m.group(0) if m else ""
            if cpos and w == "case": arms += 1
            elif cpos and w == "esac" and arms: arms -= 1
            cpos = w in CPOS_KW
        if ch in ";&|(\n": cpos = True
        if ch in "\x27\x22": q = ch
        elif ch == "(": depth += 1
        elif ch == ")" and arms > 0 and depth == 1: pass    # the end of a case pattern
        elif ch == ")":
            depth -= 1
            if depth == 0: return j + 1
        bedge = ch in " \t\n;&|()"
        j += 1
    return None

def subst(s):
    # (Like subst() in the kill guard below, which masks a body as "$_".) Mask every command substitution that runs ($( ), backticks, <( ), >( )) outside single
    # quotes, double-quoted ones included, and return (masked text, bodies). The bodies are
    # checked on their own; the masked text then tokenizes even when the bodies hold quotes of
    # their own (2026-11-23: "$(tmux show -t "$t")" broke the tokenizer, and the guard passed).
    # None when a substitution does not close: the caller falls back to coarse().
    out, bodies, i, n, dq, edge, br = [], [], 0, len(s), False, True, 0    # edge: a word starts; br: ${ depth
    while i < n:
        c = s[i]
        if c == "\\":
            out.append(s[i:i + 2]); i += 2; edge = False; continue
        if c == "$" and s[i + 1:i + 2] == "{":
            br += 1; out.append("${"); i += 2; edge = False; continue
        if c == "}" and br:
            br -= 1; out.append(c); i += 1; edge = False; continue
        if c == "#" and not dq and edge and not br:
            while i < n and s[i] != "\n": i += 1      # a comment: bash runs none of it
            continue
        if c == "\x27" and not dq:
            j = s.find("\x27", i + 1)
            if j < 0:                                   # unclosed (# don\x27t ...): a literal, as main reads it
                out.append(c); i += 1; edge = False; continue
            out.append(s[i:j + 1]); i = j + 1; edge = False; continue
        if c == "\x22":
            dq = not dq; out.append(c); i += 1; edge = False; continue
        if c == "`":
            j = i + 1
            while j < n and s[j] != "`":
                j += 2 if s[j] == "\\" else 1
            if j >= n: return None
            bodies.append(s[i + 1:j]); out.append("_"); i = j + 1; edge = False; continue
        if s[i:i + 2] in ("$(", "<(", ">(") and not (dq and c != "$"):
            j = sub_end(s, i + 2)
            if j is None: return None
            bodies.append(s[i + 2:j - 1]); out.append("_"); i = j; edge = False; continue
        out.append(c); i += 1; edge = c in " \t\n;&|("
    return "".join(out), bodies

def body_cmds(s):
    # the commands of a substitution body with quoted punctuation kept as words (echo \x27|\x27 is
    # no pipe): non-POSIX shlex keeps quotes on a word, each word is unquoted afterwards
    ph, o, i, q = {}, [], 0, None          # \x22 \| \; ... outside single quotes: placeheld
    while i < len(s):
        c = s[i]
        if c == "\\" and q != "\x27" and i + 1 < len(s):
            k = "\x00%d\x00" % len(ph)
            ph[k] = s[i:i + 2]; o.append(k); i += 2; continue
        if q:
            if c == q: q = None
        elif c in "\x27\x22" and (c == "\x22" or s.find("\x27", i + 1) >= 0): q = c
        o.append(c); i += 1
    s = "".join(o)
    back = lambda t: re.sub("\x00(\\d+)\x00", lambda m: ph["\x00%s\x00" % m.group(1)], t)
    lx = shlex.shlex(s, posix=False, punctuation_chars=True)
    lx.whitespace_split = True; lx.commenters = ""
    try: raw = list(lx)
    except ValueError: return None
    out, cur, k = [], [], 0
    while k < len(raw):
        t = raw[k]; k += 1
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\+?=", t) and k < len(raw) and raw[k] == "(":
            d = 0                                   # cmd=( ... ): an array literal, not a command
            while k < len(raw):
                d += raw[k].count("(") - raw[k].count(")") if not raw[k].strip(";&|()") else 0
                k += 1
                if d <= 0: break
            cur.append(t + "()"); continue
        if t in OPS or (t and not t.strip(";&|()")):
            if cur: out.append(cur)
            cur = []
        else:
            try: cur.append("".join(shlex.split(back(t))).translate(QBACK))
            except ValueError: cur.append(back(t))
    if cur: out.append(cur)
    return out

QOPS = {";": "\x11", "&": "\x12", "|": "\x13", "(": "\x14", ")": "\x15", "<": "\x16", ">": "\x17", "\n": "\x18",
        " ": "\x19", "\t": "\x1a"}               # spaces too: --context="Team A/staging" stays one word
XLEGACY = False
QBACK = {ord(v): k for k, v in QOPS.items()}

def qmask(t):
    # inside quoted spans (also inside a word: --message="a; b") operator characters and the
    # spaces become inert stand-ins, so only unquoted operators separate commands in the added
    # view below; the quoted words themselves stay (-n "staging", "--help")
    out, i, n = [], 0, len(t)
    while i < n:
        c = t[i]
        if c == "\\": out.append(t[i:i + 2]); i += 2; continue
        if c in "\x27\x22":
            j = i + 1
            while j < n and t[j] != c: j += 2 if (c == "\x22" and t[j] == "\\") else 1
            if j >= n: out.append(t[i:]); break
            out.append(c + "".join(QOPS.get(ch, ch) for ch in t[i + 1:j]) + c); i = j + 1; continue
        out.append(c); i += 1
    return "".join(out)

def hits(s, depth=0, sub=None):
    # A substitution runs even inside double quotes, where the posix tokenizer keeps it inside
    # one word: check every body on its own first (read from `sub`, the text without heredoc bodies).
    m = subst(s if sub is None else sub) if depth < 4 else None
    if m is not None and any(hits(b, depth + 1) for b in m[1]): return True
    if depth:                    # a body: comments out (subst), then lines become commands
        cmds = body_cmds(qmask(m[0] if m is not None else s).replace("\n", " ; "))
        if cmds is not None: return any(scan(c) for c in cmds)
        s = s.replace("\n", " ; ")
    if m is not None and not depth:
        # the top level once more, comments and heredoc bodies out and substitutions masked, with
        # ");" read as a separator: POD=$(kubectl get ...); kubectl exec ... and for p in $(...); do
        # kubectl exec ... were glued into the previous command. An added view: it only adds blocks.
        cmds = body_cmds(qmask(m[0]).replace("\n", " ; "))
        if cmds is not None and any(scan(c) for c in cmds): return True
        # the raw top-level text (heredoc bodies included) is the job of main_verdict(), read as before
        return False
    t = toks(s)
    if t is None:
        # Unbalanced quotes: the shell would reject this anyway. Only flag it when the
        # raw text plausibly holds a kube exec, so a broken echo is not blocked.
        return bool(re.search(r"(kubectl|oc)\b[^\n]*\b(exec|attach|cp|debug|port-forward)\b", s))
    return any(scan(c) for c in commands(t))

def main_verdict():
    # the verdict exactly as the guard reached it before this change (its unbalanced-quote fallback
    # is not exempted by a local context): whatever it blocks stays blocked
    t = toks(CMD)
    if t is None:
        return bool(re.search(r"(kubectl|oc)\b[^\n]*\b(exec|attach|cp|debug|port-forward)\b", CMD))
    global XLEGACY
    XLEGACY = True                       # the scan as it was before this change
    try: return any(scan(c) for c in commands(t)) and not local_context()
    finally: XLEGACY = False

print("block" if main_verdict() or (hits(CMD, 0, NOHD) and not local_context()) else "ok")
' 2>/dev/null || echo died)
  case "$_VERDICT" in ok|block) ;; *) _VERDICT=died ;; esac   # empty or garbled output: as if it died
  if [ "$_VERDICT" = "died" ]; then     # the check could not run: block only a visible exec-class verb
    # an exec-class verb after kubectl/oc/kubecolor in the same segment
    # the verb right after kubectl's own flags (kubectl -n x exec, --context=y exec), not any later word
    if printf '%s' "$_TE" | grep -Eq '(^|[^[:alnum:]_.-])(kubectl|kubecolor|oc|k)([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(exec|attach|port-forward|debug|cp|rsh|node-shell|proxy)([^[:alnum:]_.-]|$)'; then _VERDICT=block; else _VERDICT=ok; fi
  fi
  if [ "$_VERDICT" = "block" ]; then
    echo "Blocked: cluster exec-class command (exec/attach/cp/debug/port-forward) against a namespace that is not visibly non-prod." >&2
    echo "This is a WRITE, not a read: it runs a process inside a live container and can OOM-kill the server in a zero-headroom pod." >&2
    echo "Get the fact from the manifest instead: kubectl get/describe, the image tag, the env block, the sealed secret, or the repo." >&2
    echo "If a human has decided to go in: re-run with MEGAVIBE_ALLOW_PROD_EXEC=1, or widen MEGAVIBE_NONPROD_PATTERN." >&2
    exit 2
  fi
fi

# ---------------------------------------------------------------------------
# Process-kill and session-kill commands by PATTERN or by SERVER.
#
# 2026-10-15 18:35: a review subagent cleaning up after a timeout test ran
# `pkill -f 'perl -e' -P 1`. The pattern also matched the tmux server (its argv
# carries the whole start command), and every tmux-hosted session died with it:
# the remote-control sessions, the Personal Assistant, and the context
# watchers. A prose prohibition in the brief is not a sandbox
# (same class as the `git rm -f` incident of 2026-10-08).
#
# Blocked when they are the command: pkill, killall, `tmux kill-server|kill-session|
# kill-window|kill-pane`, `launchctl bootout|unload|remove|stop|kill|disable|bootstrap`
# and `launchctl kickstart -k`. NOT blocked: `kill <pid>` (a PID you started),
# `tmux ls|new|send-keys|capture-pane|attach`, `launchctl list|print|kickstart`, and
# `launchctl bootstrap gui/<uid> ~/Library/LaunchAgents/<name>.plist` (loading a user agent
# stops nothing; any other bootstrap form stays blocked).
# Parsed with shlex like the exec guard above, so the words inside quotes, an
# echo, a commit message or a heredoc body are not commands; `bash -c "pkill x"`,
# `sudo pkill x`, `env X=1 pkill x`, `eval`, `find -exec` and every command substitution
# (inside double quotes too) are. Text that cannot be tokenized fails CLOSED: a kill verb
# anywhere in it blocks (2026-11-23: nested quotes in "$( )" made the tokenizer fail, the
# guard passed `tmux kill-server`, and the live tmux server died). A check that cannot run
# blocks when the text visibly names a kill verb (a broken python3 must not block all tmux).
# A tmux kill verb passes only with -L and a literal non-"default" name that is not the $TMUX
# socket (inside tmux, $TMUX overrides TMUX_TMPDIR, so only -L reaches another server; any -S
# keeps the block). HACK: a net, not a wall; the README lists what it does not read
# (tmux sequences and prefixes, trap, heredocs fed to a shell, more wrappers). Escape hatch for a human decision:
# MEGAVIBE_ALLOW_KILL=1 (environment or an inline prefix). Needs python3; without
# it the guard is skipped (same posture as the other guards here).
# ---------------------------------------------------------------------------
case "$COMMAND" in
  *pkill*|*killall*|*tmux*|*launchctl*) _MAYBE_KILL=1 ;;
  *) _MAYBE_KILL=0
     # pk''ill, tm\<newline>ux: only when the case-folded text hints at one, strip quotes, backslashes
     # and newlines with case kept (printenv TMUX is no tmux). Not ${//}: quadratic in bash 3.2.
     case "$_TE" in
       *pkill*|*killall*|*tmux*|*launchctl*)
         case "$(printf '%s' "$COMMAND" | tr -d "\"'\\\\\n")" in
           *pkill*|*killall*|*tmux*|*launchctl*) _MAYBE_KILL=1 ;;
         esac ;;
     esac ;;
esac
if [ "$_MAYBE_KILL" = "1" ] && [ "${MEGAVIBE_ALLOW_KILL:-0}" != "1" ] && command -v python3 &>/dev/null; then
  _KV=$(printf '%s' "$COMMAND" | python3 -I -c '
import os, re, shlex, sys

CMD = sys.stdin.read()
RAW_CMD = CMD
# Heredoc bodies are text, not commands: drop the body of EVERY heredoc started on a line
# (cat <<A <<B has two), up to its delimiter line: matched exactly, as bash does (<<- strips
# leading tabs only; an indented "  EOF" inside a commit message does not close it).
# A <<WORD counts only when a later line closes it: "mention <<EOF" in a commit message or
# $((1 << SHIFT)) would otherwise swallow every later line, a kill included.

def in_arith(line, pos):
    # is pos inside a $(( ... )) on this line? (<< there is a shift, no heredoc)
    return any(m.start() < pos < m.end() for m in re.finditer(r"\$\(\(.*?\)\)", line))
def heredoc_openers(line):
    # (dash, delimiter) for each <<WORD on a line; a quoted delimiter is taken whole, spaces included;
    # a << inside $(( )) is a shift, no heredoc
    return [(m.group(1), m.group(3) if m.group(3) is not None else m.group(4))
            for m in re.finditer(r"(?<!<)<<(?!<)(-?)\s*(?:([\x27\"])(.*?)\2|\\?([^\s;|&<>()\x27\"]+))", line)
            if not in_arith(line, m.start())]
out, pending, LINES = [], [], CMD.split("\n")
closes = lambda d, dash, k: any((x.lstrip("\t") if dash else x) == d for x in LINES[k + 1:])
for k, line in enumerate(LINES):
    if pending:
        if (line.lstrip("\t") if pending[0][1] else line) == pending[0][0]: pending.pop(0)
        continue
    out.append(line)
    pending = [(d, bool(x)) for x, d in heredoc_openers(line) if closes(d, bool(x), k)]
CMD_NL = "\n".join(out).replace("\\\n", "")
CMD = CMD_NL.replace("\n", " ; ")
# the text exactly as the guard prepared it before this change, for main_view() below
_mo, _mp = [], []
for line in RAW_CMD.split("\n"):
    if _mp:
        if line.strip() == _mp[0]: _mp.pop(0)
        continue
    _mo.append(line)
    _mp = re.findall(r"(?<!<)<<(?!<)-?\s*\\?[\x27\"]?([A-Za-z_][A-Za-z0-9_]*)[\x27\"]?", line)
CMD_MAIN = "\n".join(_mo).replace("\\\n", "").replace("\n", " ; ")

# The bootstrap exception holds only when the WHOLE command text is that one simple command: nothing
# before it, no wrapper, no substitution, no second command. Reading around the words (an env
# assignment, a process substitution, a quoted argument) found a new spelling in every review round.
SIMPLE_BOOTSTRAP = re.fullmatch(r"\s*launchctl\s+bootstrap\s+(?:gui|user)/[0-9]+\s+\"?(?:~|\$HOME)/[A-Za-z0-9._ /-]+\.plist\"?(?:\s+(?:[0-9]?>>?\s*/dev/null|&>>?\s*/dev/null|[0-9]?>&[0-9]))*\s*", CMD)
KILLERS = {"pkill", "killall"}
TMUX_VERBS = {"kill-server", "kill-session", "kill-window", "kill-pane"}
LAUNCHCTL_VERBS = {"bootout", "unload", "remove", "stop", "kill", "bootstrap", "disable"}
WRAPPER_OPTS = {"sudo": {"-u","-g","-h","-p","-C","-T","-r","-t","-U","-D","-R"}, "doas": {"-u","-C"},
                "env": {"-u","-C","-S","-P"}, "nice": {"-n"}, "stdbuf": {"-i","-o","-e"},
                "timeout": {"-s","-k"}, "nohup": set(), "command": set(),
                "time": set(), "builtin": set(),
                "xargs": {"-I","-n","-P","-L","-s","-E","-d","-a","-J","-R","-S"}}
WRAPPER_OPTS["ex" + "ec"] = {"-a"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "fi", "done"}
SHELLS = {"sh", "bash", "zsh", "ksh", "dash"}
OPS = {";", "&&", "||", "|", "&", "\n", "(", ")", "|&", ";;"}

def split_tokens(s):
    # Non-POSIX mode keeps the quotes on a word, so a QUOTED ";" or "&&" is a word
    # (echo ";" pkill x prints text) and only a bare one is an operator.
    lx = shlex.shlex(s, posix=False, punctuation_chars=True)
    lx.whitespace_split = True
    lx.commenters = ""
    try:
        return list(lx)
    except ValueError:
        return None

WORD_RE = re.compile(r"[A-Za-z_!{]+")
CPOS_KW = ("then", "do", "else", "elif", "if", "while", "until", "!", "{")
def sub_end(s, j, d=0):
    # s[j] is the first character after "$(" / "<(" / ">(": the index just past the matching ")",
    # or None. Each $( ) is its own frame with its own quote state (a ")" or a quote inside a
    # nested "$( ... )" belongs to that frame); comments, ${ }, backticks and case arms are read
    # the way bash reads them, case/esac only in command position.
    n, q, depth, bedge, bbr, arms, cpos = len(s), None, 1, True, 0, 0, True
    if d > 50: return None
    while j < n:
        ch = s[j]
        if q == "\x27":
            if ch == "\x27": q = None
            j += 1; continue
        if ch == "\\": j += 2; bedge = False; continue
        if ch == "$" and s[j + 1:j + 2] == "(":
            k = sub_end(s, j + 2, d + 1)
            if k is None: return None
            j = k; bedge = False; cpos = False; continue
        if ch == "`":
            k = j + 1
            while k < n and s[k] != "`": k += 2 if s[k] == "\\" else 1
            if k >= n: return None
            j = k + 1; bedge = False; continue
        if q == "\x22":
            if ch == "\x22": q = None
            j += 1; continue
        if ch == "$" and s[j + 1:j + 2] == "{": bbr += 1; j += 2; bedge = False; continue
        if ch == "}" and bbr: bbr -= 1; j += 1; bedge = False; continue
        if ch == "#" and bedge and not bbr:              # a comment inside the body: to its newline
            while j < n and s[j] != "\n": j += 1
            continue
        if bedge and not ch.isspace():                  # a word starts: is it in command position?
            m = WORD_RE.match(s, j); w = m.group(0) if m else ""
            if cpos and w == "case": arms += 1
            elif cpos and w == "esac" and arms: arms -= 1
            cpos = w in CPOS_KW
        if ch in ";&|(\n": cpos = True
        if ch in "\x27\x22": q = ch
        elif ch == "(": depth += 1
        elif ch == ")" and arms > 0 and depth == 1: pass    # the end of a case pattern
        elif ch == ")":
            depth -= 1
            if depth == 0: return j + 1
        bedge = ch in " \t\n;&|()"
        j += 1
    return None

def subst(s):
    # Mask every command substitution that runs ($( ), backticks, <( ), >( )) outside single
    # quotes, double-quoted ones included, and return (masked text, bodies). The bodies are
    # checked on their own; the masked text then tokenizes even when the bodies hold quotes of
    # their own (2026-11-23: "$(tmux show -t "$t")" broke the tokenizer, and the guard passed).
    # None when a substitution does not close: the caller falls back to coarse().
    out, bodies, i, n, dq, edge, br = [], [], 0, len(s), False, True, 0    # edge: a word starts; br: ${ depth
    while i < n:
        c = s[i]
        if c == "\\":
            out.append(s[i:i + 2]); i += 2; edge = False; continue
        if c == "$" and s[i + 1:i + 2] == "{":
            br += 1; out.append("${"); i += 2; edge = False; continue
        if c == "}" and br:
            br -= 1; out.append(c); i += 1; edge = False; continue
        if c == "#" and not dq and edge and not br:
            while i < n and s[i] != "\n": i += 1      # a comment: bash runs none of it
            continue
        if c == "\x27" and not dq:
            j = s.find("\x27", i + 1)
            if j < 0:                                   # unclosed (# don\x27t ...): a literal, as main reads it
                out.append(c); i += 1; edge = False; continue
            out.append(s[i:j + 1]); i = j + 1; edge = False; continue
        if c == "\x22":
            dq = not dq; out.append(c); i += 1; edge = False; continue
        if c == "`":
            j = i + 1
            while j < n and s[j] != "`":
                j += 2 if s[j] == "\\" else 1
            if j >= n: return None
            bodies.append(s[i + 1:j]); out.append("$_"); i = j + 1; edge = False; continue
        if s[i:i + 2] in ("$(", "<(", ">(") and not (dq and c != "$"):
            j = sub_end(s, i + 2)
            if j is None: return None
            bodies.append(s[i + 2:j - 1]); out.append("$_"); i = j; edge = False; continue
        out.append(c); i += 1; edge = c in " \t\n;&|("
    return "".join(out), bodies

W = r"(?<![\w.-])"
def coarse(s):
    # Text that cannot be parsed: block when a kill verb appears as a word at all. A false block
    # costs a human decision (MEGAVIBE_ALLOW_KILL=1); a false pass cost the tmux server.
    if s and not s.startswith("\x00"):
        u = re.sub(r"[\x22\x27\\]", "", s)              # kill-"server" is kill-server
        if u != s and coarse("\x00" + u): return True
    s = s.lstrip("\x00")
    if re.search(W + r"(pkill|killall)(?![\w.-])", s): return True
    if re.search(W + r"tmux(?![\w.-])", s) and re.search(W + r"kill-(server|session|window|pane)(?![\w-])", s): return True
    if re.search(W + r"launchctl(?![\w.-])", s) and re.search(W + r"(bootout|unload|remove|stop|kill|bootstrap|disable)(?![\w-])|kickstart(\s+-\w+)*\s+-\w*k", s): return True
    return False

ESC_PH = {"\\\\": "\x03", "\\\x22": "\x01", "\\\x27": "\x02", "\\(": "\x04", "\\)": "\x05",
          "\\;": "\x06", "\\&": "\x07", "\\|": "\x08", "\\<": "\x0e", "\\>": "\x0f"}
ESC_BACK = {v: k for k, v in ESC_PH.items()}
# inside a quoted span (also one starting mid-word: --message="a (b)") operators and spaces are
# inert stand-ins, so the non-POSIX tokenizer keeps the word whole; unq() restores them
QIN = {";": "\x11", "&": "\x12", "|": "\x13", "(": "\x14", ")": "\x15", "<": "\x16", ">": "\x17",
       " ": "\x19", "\t": "\x1a"}
ESC_BACK.update({v: k for k, v in QIN.items()})
def nl_seps(s):
    # newlines outside quotes become " ; "; inside a quoted word (a bash -c script) they stay, so
    # comments in that script still end at their line. An unclosed single quote is a literal.
    # An escaped quote or backslash OUTSIDE single quotes becomes a placeholder (unq() restores it):
    # non-POSIX shlex ends a quoted word at an escaped quote ("a\x5c"" ...), which swallowed a kill.
    # Inside single quotes a backslash is literal, so nothing there is replaced.
    out, i, n, q = [], 0, len(s), None
    while i < n:
        c = s[i]
        if c == "\\" and q != "\x27": out.append(ESC_PH.get(s[i:i + 2], s[i:i + 2])); i += 2; continue
        if q:
            if c == q: q = None
            elif c in QIN: out.append(QIN[c]); i += 1; continue
        elif c == "\x22" or (c == "\x27" and s.find("\x27", i + 1) >= 0): q = c
        elif c == "\n": out.append(" ; "); i += 1; continue
        out.append(c); i += 1
    return "".join(out)

def case_patterns_out(t):
    # case WORD in PAT) ...;; PAT) ...;; esac: the patterns are words to match, not commands
    # (a pattern named pkill is no kill); the arm bodies stay and are checked
    # One forward pass (a lazy regex over the whole text backtracked for seconds on many "case"
    # words without an "esac"): each case ... in ... esac span, in order, patterns replaced by ";".
    if "esac" not in t: return t
    out, pos = [], 0
    for m in re.finditer(r"(?<![\w-])case(?![\w-])", t):
        if m.start() < pos: continue
        i_in = re.compile(r"\sin(?![\w-])").search(t, m.end())
        e = re.compile(r"(?<![\w-])esac(?![\w-])").search(t, i_in.end()) if i_in else None
        if not e: break
        out.append(t[pos:i_in.end()])
        out.append(re.sub(r"(^|;;|;&|;;&)(\s*)\(?(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^;()\n\x22\x27])*\)", r"\1\2 ; ", t[i_in.end():e.start()]))   # quoted ) in a pattern is text
        pos = e.start()
    out.append(t[pos:])
    return "".join(out)

def drop_heredocs(t):
    # heredoc bodies (closed ones) out of a shell text, as for the whole command above; returns the
    # text and the bodies of UNQUOTED heredocs, whose $( ) and backticks bash still runs
    lines, out, pend, live, body = t.split("\n"), [], [], [], []
    for k, line in enumerate(lines):
        if pend:
            if (line.lstrip("\t") if pend[0][1] else line) == pend[0][0]:
                if pend[0][2]: live.append("\n".join(body))
                pend.pop(0); body = []
            else: body.append(line)
            continue
        out.append(line)
        pend = [(d, bool(x), not q) for x, q, d in heredoc_openers_q(line)
                if any((y.lstrip("\t") if x else y) == d for y in lines[k + 1:])]
    return "\n".join(out), live

def heredoc_openers_q(line):
    # (dash, quoted, delimiter) for each <<WORD on a line
    # groups: 1 dash, 2 quote char, 3 quoted delimiter, 4 a backslash (\EOF quotes too), 5 bare word
    return [(m.group(1), bool(m.group(2) or m.group(4)), m.group(3) if m.group(3) is not None else m.group(5))
            for m in re.finditer(r"(?<!<)<<(?!<)(-?)\s*(?:([\x27\"])(.*?)\2|(\\)?([^\s;|&<>()\x27\"]+))", line)
            if not in_arith(line, m.start())]

def live_body_kills(b, depth):
    # $( ) and backticks inside an unquoted heredoc body run (an escaped \$( or \` does not): check each
    i, n = 0, len(b)
    while i < n:
        c = b[i]
        if c == "\\": i += 2; continue
        if b.startswith("$(", i):
            j = sub_end(b, i + 2)
            if j is None: return coarse(b[i:])
            if check(b[i + 2:j - 1], depth + 1): return True
            i = j; continue
        if c == "`":
            j = i + 1
            while j < n and b[j] != "`": j += 2 if b[j] == "\\" else 1
            if j >= n: return coarse(b[i:])
            if check(b[i + 1:j], depth + 1): return True
            i = j + 1; continue
        i += 1
    return False

def check(s, depth=0):
    if depth > 4: return coarse(s)
    if depth and "<<" in s:
        s, live = drop_heredocs(s)
        if any(live_body_kills(b, depth) for b in live): return True
    m = subst(s)
    if m is None: return coarse(s)
    masked, bodies = m
    if any(check(b, depth + 1) for b in bodies): return True
    masked = case_patterns_out(masked)               # before newlines become separators (multi-line case)
    masked = nl_seps(masked)                         # unquoted newlines separate; escapes placeheld
    t = split_tokens(masked)
    if t is None: return coarse(masked)
    return any(scan(c, depth) for c in commands(t))

def tmux_verb(argv):
    # the first word after tmux global options; -c, -f, -L, -S and -T take a value, attached
    # (-Lname, -vLname) or as the next word (-vL name)
    i = 1
    while i < len(argv) and argv[i].startswith("-") and argv[i] != "-":
        a = argv[i]; i += 1
        if a == "--": break
        m = re.match(r"^-[A-Za-z0-9]*?[LScfT](.*)$", a)
        if m and not m.group(1): i += 1
    return argv[i] if i < len(argv) else None

def other_server(argv):
    # tmux -L NAME talks to that server even inside tmux (where $TMUX names the live socket and wins
    # over TMUX_TMPDIR). Allowed only when every selector is -L with a literal name other than
    # "default" that is not the socket $TMUX names (compared case-insensitively, as macOS paths are),
    # no -S is given (a path can alias the live socket in ways not visible here), and the command
    # neither switches user nor makes links (ln) that could retarget the name before tmux runs.
    socks, i = [], 1
    while i < len(argv) and argv[i].startswith("-") and argv[i] != "-":
        a = argv[i]; i += 1
        if a == "--": break
        m = re.match(r"^-[A-Za-z0-9]*?([LScfT])(.*)$", a)
        if m:
            v = m.group(2)
            if not v:
                if i >= len(argv): return False
                v = argv[i]; i += 1
            if m.group(1) in "LS": socks.append((m.group(1), v))
    if not socks or any(k == "S" for k, _ in socks): return False
    if re.search(r"(?<![\w.-])(sudo|doas|su|runuser|pkexec)(?![\w.-])", RAW_CMD): return False   # another user
    if re.search(r"(?<![\w.-])ln(?![\w.-])", RAW_CMD): return False                              # links made here
    livep = os.environ.get("TMUX", "").rsplit(",", 2)[0]     # socket,pid,session: the path may hold commas
    live = os.path.basename(livep).lower()
    live_real = os.path.realpath(livep).lower() if livep else ""
    for _, v in socks:                                   # only -L remains here (any -S returned above)
        if not v or re.search(r"[$`*?\[~{]", v): return False
        if not re.fullmatch(r"[A-Za-z0-9._-]+", v) or not v.strip("."): return False    # not . or ..
        # the socket is <TMUX_TMPDIR or /tmp>/tmux-UID/NAME; a symlink there named NAME could
        # point at the default socket. A TMUX_TMPDIR set in the command itself must be literal.
        env_dir = os.environ.get("TMUX_TMPDIR") or "/tmp"
        if not env_dir.startswith("/"): return False      # relative: resolved after any cd, not here
        dirs = {env_dir, "/tmp", "/private/tmp"}
        if re.search(r"TMUX_TMPDIR\s*\+=", re.sub(r"[\x22\x27\\]", "", RAW_CMD)): return False    # appended
        if len(re.findall(r"TMUX_TMPDIR=", re.sub(r"[\x22\x27\\]", "", RAW_CMD))) != len(re.findall(r"TMUX_TMPDIR=", RAW_CMD)):
            return False                                # assigned in pieces: the directory is not known here
        for mm in re.finditer(r"TMUX_TMPDIR=", RAW_CMD):     # an assignment (not -u, not a mention)
            lit = re.compile(r"TMUX_TMPDIR=(/[A-Za-z0-9._/-]+)(?=$|[\s;&|)])").match(RAW_CMD, mm.start())
            if not lit or RAW_CMD[mm.start() - 1:mm.start()] in ("\x22", "\x27"): return False
            dirs.add(lit.group(1))
        paths = [os.path.join(d, "tmux-%d" % os.getuid(), v) for d in dirs]
        names = [v] + [os.path.basename(os.path.realpath(x)) for x in paths]
        if any(x.lower() in ("default", "", live) for x in names): return False
        if live_real and any(os.path.realpath(x).lower() == live_real for x in paths): return False
        if any(os.path.realpath(x).lower() == os.path.realpath(os.path.join(os.path.dirname(x), "default")).lower()
               for x in paths): return False                        # NAME and default are one socket
    return True

def unq(tok):
    tok = "".join(ESC_BACK.get(ch, ch) for ch in tok)
    try:
        w = shlex.split(tok)
        return "".join(w) if w else ""
    except ValueError:
        return tok

def commands(tokens):
    cur, k = [], 0
    while k < len(tokens):
        t = tokens[k]; k += 1
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\+?=", t) and k < len(tokens) and tokens[k] == "(":
            d = 0                                   # cmd=( ... ): an array literal, not a command
            while k < len(tokens):
                if not tokens[k].strip(";&|()"): d += tokens[k].count("(") - tokens[k].count(")")
                k += 1
                if d <= 0: break
            cur.append(t + "()"); continue
        if t in OPS or (t and not t.strip(";&|()")):     # "(x);" arrives as ")" + ";" glued: ");"
            if cur: yield [unq(x) for x in cur]
            cur = []
        else:
            cur.append(t)
    if cur: yield [unq(x) for x in cur]

def verb(argv, valued):
    i = 1
    while i < len(argv):
        a = argv[i]
        if a.startswith("-"):
            i += 2 if a in valued else 1
            continue
        return a
    return None

def user_agent_bootstrap(argv):
    # bootstrap gui/UID ~/Library/LaunchAgents/NAME.plist only LOADS a user agent (stops
    # nothing): exactly one user-domain target and one plist file directly under the user own
    # LaunchAgents folder, no option, no dotdot. A system domain, a LaunchDaemons path, a
    # second plist or anything else stays blocked.
    rest = argv[2:]
    cut = next((k for k, x in enumerate(rest) if re.match(r"^[0-9]*[<>&]", x)), None)
    if cut is not None:
        if cut > 0 and re.match(r"^[0-9]$", rest[cut - 1]): cut -= 1     # the 2 of 2>/dev/null
        tail = " ".join(rest[cut:])
        redir = r"([0-9]? ?>>? ?/dev/null|&>>? ?/dev/null|[0-9]? ?>& ?[0-9])"
        if not re.fullmatch(redir + "( " + redir + ")*", tail): return False
        rest = rest[:cut]
    if len(rest) != 2 or any(x.startswith("-") for x in rest): return False
    dom, path = rest
    m = re.match(r"^(gui|user)/([0-9]+)$", dom)
    if not m or int(m.group(2)) != os.getuid(): return False
    home = os.path.expanduser("~")
    if path.startswith("~/"): path = home + path[1:]
    elif path.startswith("$HOME/"): path = home + path[5:]
    if ".." in path.split("/") or not re.match(r"^[A-Za-z0-9._/ -]+$", path): return False
    pre = home + "/Library/LaunchAgents/"
    if os.path.exists(path) and not os.path.realpath(path).startswith(os.path.realpath(pre) + "/"): return False
    return path.startswith(pre) and path.endswith(".plist") and "/" not in path[len(pre):] and len(path) > len(pre) + 6

def scan(argv, depth=0):
    if not argv: return False
    if depth > 6: return coarse(" ".join(argv))     # too deep to follow: judge the words
    i = 0
    while i < len(argv):
        a = argv[i]; b = os.path.basename(a)
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", a):
            if a == "MEGAVIBE_ALLOW_KILL=1": return False
            i += 1; continue
        if a in KEYWORDS:
            i += 1; continue
        if b in WRAPPER_OPTS:
            i += 1
            while i < len(argv) and argv[i].startswith("-") and argv[i] != "-":
                opt = argv[i]; i += 1
                if b == "command" and re.match(r"^-[A-Za-z]*[vV]", opt): return False   # command -v NAME: a lookup
                if b == "env" and re.match(r"^(-[A-Za-z]*S|--split-string)", opt) and any("launchctl" in x for x in [opt] + argv[i:]): return True   # env -S runs a split string: not parsed here, so blocked
                if opt == "--": break
                if opt in WRAPPER_OPTS[b] and i < len(argv): i += 1
            while i < len(argv) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[i]):
                if argv[i] == "MEGAVIBE_ALLOW_KILL=1": return False
                i += 1
            if b == "timeout" and i < len(argv) and re.match(r"^[0-9.]+[smhd]?$", argv[i]): i += 1
            continue
        break
    if i >= len(argv): return False
    argv = argv[i:]
    base = os.path.basename(argv[0])
    if base in SHELLS:
        for j, a in enumerate(argv[1:], 1):
            if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", a) and j + 1 < len(argv):
                if LEGACY:                     # main_view: the body as the guard read it before this change
                    t = split_tokens(argv[j + 1])
                    return t is not None and any(scan(c, depth + 1) for c in commands(t))
                return check(argv[j + 1], depth + 1)
        return False
    if base == "eval":
        return check(" ".join(argv[1:]), depth + 1)
    if base == "find":
        for j, a in enumerate(argv):
            if a in ("-exec", "-execdir", "-ok", "-okdir"):
                k = next((x for x in range(j + 1, len(argv)) if argv[x] in (";", "+")), len(argv))
                if scan(argv[j + 1:k], depth + 1): return True
        return False
    if base in KILLERS:
        return not ("--help" in argv or "-h" in argv)
    if base == "tmux":
        return tmux_verb(argv) in TMUX_VERBS and not other_server(argv)
    if base == "launchctl":
        v = verb(argv, set())
        if v == "kickstart": return any(re.match(r"^-[A-Za-z]*k[A-Za-z]*$", x) for x in argv[1:])
        if v == "bootstrap": return not (SIMPLE_BOOTSTRAP and user_agent_bootstrap(argv))
        return v in LAUNCHCTL_VERBS
    return False

LEGACY = False
def main_view(c):
    # the command as the guard read it before substitutions were checked (no masking, no comment
    # handling): whatever that view blocks stays blocked, so a scanner mistake can only add blocks
    global LEGACY
    t = split_tokens(c)
    if t is None: return False
    cmds, cur = [], []
    for x in t:                          # the separators main used (no grouped ");" here)
        if x in OPS:
            if cur: cmds.append([unq(w) for w in cur])
            cur = []
        else: cur.append(x)
    if cur: cmds.append([unq(w) for w in cur])
    LEGACY = True                        # shell bodies read as before, too
    try: return any(scan(x) for x in cmds)
    finally: LEGACY = False

# $( ) and backticks in an UNQUOTED top-level heredoc body run too (cat <<EOF ... $(cmd) ... EOF)
def top_live(raw):
    # bodies of unquoted heredocs whose opener stands outside quotes (a <<EOF inside a quoted
    # commit message is text); quote state is followed across lines, bodies are not scanned for it
    lines, live, pend, body, q = raw.split("\n"), [], [], [], None
    for k, line in enumerate(lines):
        if pend:
            if (line.lstrip("\t") if pend[0][1] else line) == pend[0][0]:
                if pend[0][2]: live.append("\n".join(body))
                pend.pop(0); body = []
            else: body.append(line)
            continue
        vis, i = [], 0
        while i < len(line):
            c = line[i]
            if q:
                if c == q: q = None
                vis.append(" "); i += 1; continue
            if c == "\\": vis.append("  "); i += 2; continue
            if c in "\x27\x22": q = c; vis.append(" "); i += 1; continue
            vis.append(c); i += 1
        pend = [(d, bool(x), not qd) for x, qd, d in heredoc_openers_q(line)
                if line.find("<<") >= 0 and "<<" in "".join(vis)
                and any((y.lstrip("\t") if x else y) == d for y in lines[k + 1:])]
    return live

TOP_LIVE = top_live(RAW_CMD.replace("\\\n", "")) if "<<" in RAW_CMD else []
print("block" if check(CMD_NL) or main_view(CMD_MAIN) or any(live_body_kills(b, 0) for b in TOP_LIVE) else "ok")
' 2>/dev/null || echo died)
  case "$_KV" in ok|block) ;; *) _KV=died ;; esac             # empty or garbled output: as if it died
  if [ "$_KV" = "died" ]; then          # the check could not run: block only a visible kill verb
    # pkill/killall where a command starts; tmux kill verbs only with tmux in the same segment
    if printf '%s' "$_TE" | grep -Eq '(^|[;&|(]|(^|[^[:alnum:]_.-])(then|do|sudo|env|exec|nohup|time))[[:space:]]*(pkill|killall)([^[:alnum:]_.-]|$)' \
       || printf '%s' "$_TE" | grep -Eq '(^|[^[:alnum:]_.-])tmux[^;&|]*[[:space:]](kill-(server|session|window|pane)|killp|killw)([^[:alnum:]_.-]|$)' \
       || { [[ $_TE == *launchctl* ]] && printf '%s' "$_TE" | grep -Eq 'launchctl[^;&|]*[[:space:]](bootout|unload|remove|stop|kill|bootstrap|disable)([^[:alnum:]_.-]|$)|launchctl[^;&|]*kickstart.*-[[:alnum:]]*k'; }; then _KV=block; else _KV=ok; fi
  fi
  if [ "$_KV" = "block" ]; then
    echo "Blocked: pkill/killall or a tmux/launchctl kill command." >&2
    echo "A pattern kill can hit the tmux server and every remote-control session with it (2026-10-15 18:35). Kill only a PID you started yourself (kill \$!, then ps -p), never a pattern, a server or a service." >&2
    echo "A throwaway tmux server you started yourself: env -u TMUX tmux -L <name> ..., and stop it with the same -L <name>: a literal name (not default, no \$variable or \$( )) passes, without -S, sudo, ln or a non-literal TMUX_TMPDIR in the same call." >&2
    echo "If a human has decided to: re-run with MEGAVIBE_ALLOW_KILL=1." >&2
    exit 2
  fi
fi

# ---------------------------------------------------------------------------
# Real deletes that skip the Trash.
#
# rm-to-trash.sh only rewrites `rm` on the command line. On 2026-10-26 an agent freed
# disk with an inline python3 heredoc (globs + shutil.rmtree) over its scratchpad; one
# glob matched a directory of finished work, and nothing was left in the Trash.
# Blocked: an interpreter (python, node, perl, ruby, ...) anywhere in a command whose
# text calls a deletion API; `rm` inside a quoted sh -c / eval body (not rewritten);
# find -delete, unlink, shred, srm, rm -P, rimraf and git clean -f in command position,
# heredoc bodies included. It reads TEXT, coarsely, after four review rounds in which a
# shell parser here kept missing new spellings: it over-blocks text that merely names
# these calls next to an interpreter word, and still misses a script FILE an
# interpreter runs, rsync --delete, mv/cp over a file, truncation, and code assembled
# at runtime. A net, not a wall.
# Escape hatch for a human decision: MEGAVIBE_ALLOW_REAL_DELETE=1 in the environment
# Claude Code runs with. Deliberately not an inline prefix: the agent that would reach
# for it is the one this guard exists to stop.
# ---------------------------------------------------------------------------
# Relevance gate (hooks fire on every call): python starts for a deleting word or any
# interpreter name. A superset of what the parser below detects, never a filter of
# its own: a narrower gate let `fs.rm(` and `'/bin/rm'` through in review.
_rd_gate() {
  local bsnl=$'\\\n'    # bash 3.2 does not expand $'..' inside a ${//} pattern: via a variable
  local c="${COMMAND//"$bsnl"/}"
  # a continuation inside a word (r\<newline>m) joins into an rm rm-to-trash.sh never sees
  [ "$c" != "$COMMAND" ] && printf '%s' "$c" | grep -Eq '(^|[^[:alnum:]_.-])rm([^[:alnum:]_.-]|$)' && return 0
  # worktree + remove in any quoting (git "worktree" remove): a bash pattern, no fork
  # _TE is the command with quotes, backslashes and brackets already out (wor"ktree" spells
  # worktree too): no second pass over the text, a per-character ${//} is quadratic in bash 3.2
  [[ $_TE == *worktree* && $_TE == *remove* ]] && return 0
  printf '%s' "$c" | grep -Eq -- '-delete|unlink|clean|shred|srm|rimraf|(^|[[:space:]])-[[:alnum:]]*P|=["'\'']?[^[:space:]]*rm|[\\"'\'']rm|r[\\"'\'']+m|[\"'\''][^[:space:]]*/rm[\"'\'']|which rm|(command|type)[[:space:]]+-[[:alpha:]]*[vVpP][[:alpha:]]*[[:space:]]+rm|git[^;|&]* rm|[[:space:]]-([[:alpha:]]*[xX]|-exec|-exec-batch)[[:space:]]' && return 0
  printf '%s' "$c" | grep -Eq '(^|[^[:alnum:]_])(python[0-9.]*|pypy[0-9.]*|node|nodejs|deno|bun|perl|ruby|php|lua|osascript|awk|gawk|mawk|sh|bash|zsh|dash|ksh|tcsh|csh|fish|eval|trap|env|xargs|parallel|source)([^[:alnum:]_]|$)' \
    && printf '%s' "$c" | grep -Eiq 'rm|remove|unlink|delete|empty'     # every pattern below contains one of these
}
# Only where deletes go to the Trash at all: without rmtrash, rm-to-trash.sh is inert, `rm`
# deletes for real, and blocking the other forms would only push agents to that rm.
_rd_trash_ready() { command -v rmtrash &>/dev/null; }      # the same condition rm-to-trash.sh uses
# ---------------------------------------------------------------------------
# Remote deletes and unresolved remote operations ask for permission: no remote Trash.
# Parse literal commands and readable local input. Functions and aliases are not expanded
# (one that can matter asks); a literal cd is followed for script paths, as are ~, $HOME and
# $PWD. A typed transport plus unresolved input, a parser failure, or the recursion limit asks.
# Local scripts contribute only same-logical-line lexical transport/delete matches.
# Existing local real-delete denials still win.
# Inspect ssh/autossh/mosh, sftp/lftp, pssh-style tools, curl on sftp/ftp URLs, docker over
# ssh, deleting rsync operations, and tmux/screen input.
# Each ask starts with a short explanation, followed by findings and the command.
# User startup files and SSH configuration are outside this command-text boundary.
# ---------------------------------------------------------------------------
_RD_LOCAL=0; _RD_REMOTE=0; _RD_CONTEXT=""
# Literal commit-message data cannot delete locally or run a script.
_RD_MESSAGE='^[[:space:]]*git[[:space:]]+commit[[:space:]]+-m[[:space:]]+("[^"$`\\]*"|'"'"'[^'"'"']*'"'"')[[:space:]]*$'
_RD_LITERAL=0
[[ "$COMMAND" =~ $_RD_MESSAGE ]] && _RD_LITERAL=1
[ "$_RD_LITERAL" = 0 ] && [ "${MEGAVIBE_ALLOW_REAL_DELETE:-0}" != "1" ] && _rd_trash_ready && _rd_gate && _RD_LOCAL=1
# A linear literal-word prefilter avoids starting Python for transport-free
# scripts. It over-approximates the files a line can run: every word and sub-word that
# names a file, relative to the directory and to each directory a cd names (an unresolved
# cd tries the parent and the subdirectories), with ~, $HOME, $PWD, simple NAME=value and
# for-loop variables and globs expanded, and the words of such a file once more (a script
# list). Python resolves executed files and applies their lexical floor separately.
# No command or file is evaluated. Reads are bounded to one MiB per file.
_rd_local_script_has_transport() {
  _RD_CONTEXT=$(printf '%s' "$COMMAND" | RD_CWD="${_TRASH_CWD:-.}" perl -e '
    use File::Glob qw(bsd_glob);
    local $/; my $text = <STDIN>;
    my $home = $ENV{HOME}; $home = "" unless defined $home;
    my $cwd = $ENV{RD_CWD}; $cwd = "." unless defined $cwd && length($cwd);
    my (@words, $word, $quote); $word = ""; $quote = "";
    for (my $i = 0; $i < length($text); $i++) {
      my $c = substr($text, $i, 1);
      if ($quote eq chr(39)) {
        if ($c eq $quote) { $quote = ""; } else { $word .= $c; }
      } elsif ($c eq "\\") {
        my $next = substr($text, ++$i, 1);
        $word .= "\\" if $quote eq q{"} && $next !~ /[\$`"\\\n]/;
        $word .= $next unless $next eq "\n";
      } elsif ($quote ne "") {
        if ($c eq $quote) { $quote = ""; } else { $word .= $c; }
      } elsif ($c eq chr(39) || $c eq q{"}) { $quote = $c;
      } elsif ($c =~ /[\s;&|<>()]/) {
        push @words, $word if length($word); $word = "";
      } else { $word .= $c; }
    }
    push @words, $word if length($word);
    my @all;
    for my $w (@words) {
      push @all, $w;
      push @all, grep { length } split(/[\s;&|<>()`"\x27]+/, $w) if $w =~ /[\s;&|<>()`"\x27]/;
    }
    my (%var, %multi);
    for my $w (@all) { $var{$1} = $2 if $w =~ /^([A-Za-z_]\w*)=(.+)$/s; }
    for (my $n = 0; $n + 2 < @all; $n++) {
      next unless $all[$n] eq "for" && $all[$n + 2] eq "in";
      my @vals;
      for (my $m = $n + 3; $m < @all && $all[$m] ne "do"; $m++) { push @vals, $all[$m]; }
      $multi{$all[$n + 1]} = [@vals];
    }
    sub xps {
      my ($p) = @_; my @r = ($p);
      for my $round (1 .. 2) {
        my @n;
        for my $q (@r) {
          if ($q =~ /\$(?:\{(\w+)\}|(\w+))/) {
            my $nm = defined($1) ? $1 : $2;
            my @vals = exists $multi{$nm} ? @{$multi{$nm}} : exists $var{$nm} ? ($var{$nm}) : ();
            if (@vals && $nm ne "HOME" && $nm ne "PWD") {
              for my $v (@vals) { (my $t = $q) =~ s/\$(?:\{\Q$nm\E\}|\Q$nm\E\b)/$v/; push @n, $t; }
              next;
            }
          }
          push @n, $q;
        }
        @r = @n; splice(@r, 20) if @r > 20;
      }
      return @r;
    }
    sub xp {
      my ($p) = @_;
      if ($p =~ s{^(?:\$HOME|\$\{HOME\}|~)(?=/|$)}{$home}) { }
      elsif ($p =~ s{^(?:\$PWD|\$\{PWD\}|~\+)(?=/|$)}{$cwd}) { }
      return undef if $p =~ /^~/ || $p =~ /[\$`]/;
      return $p;
    }
    my @bases = ($cwd);
    for (my $n = 0; $n < @all; $n++) {
      next unless $all[$n] eq "cd" || $all[$n] eq "pushd";
      my $j = $n + 1;
      while ($j < @all && ($all[$j] eq "--" || $all[$j] =~ /^-[PLe\@]+$/ || ($all[$n] eq "pushd" && $all[$j] eq "-n"))) { $j++; }
      for my $t (($j < @all ? $all[$j] : ()), "~") {
        for my $e (xps($t)) {
          my $p = xp($e);
          if (!defined $p) {
            push @bases, "$cwd/..";
            if (opendir(my $d, $cwd)) { my @sd = grep { !/^\./ && -d "$cwd/$_" } readdir($d); closedir $d; splice(@sd, 40) if @sd > 40; push @bases, map { "$cwd/$_" } @sd; }
            next;
          }
          next unless length($p);
          if ($p =~ m{^/}) { push @bases, $p; }
          else { my @cur = @bases; push @bases, map { "$_/$p" } @cur; }
        }
      }
      splice(@bases, 64) if @bases > 64;
    }
    sub body {
      my ($p) = @_;
      return undef unless -f $p && -s $p <= 1048576;
      open(my $f, "<", $p) or return undef;
      my $b = <$f>; close $f;
      return undef if !defined $b || index(substr($b, 0, 256), "\0") >= 0;
      return $b;
    }
    my ($CLEAN, $new) = ("", undef);
    sub hits {
      my ($b) = @_;
      $b =~ s/\\\r?\n//g;
      my ($quote, $escape, $comment, $clean) = ("", 0, 0, "");
      for (my $i = 0; $i < length($b); $i++) {
        my $c = substr($b, $i, 1);
        if ($c eq "\n") { $comment = 0; $escape = 0; }
        elsif ($comment) { next; }
        elsif ($escape) { $escape = 0; }
        elsif ($c eq "\\" && $quote ne chr(39)) { $escape = 1; }
        elsif (length($quote)) { $quote = "" if $c eq $quote; }
        elsif ($c eq chr(39) || $c eq q{"}) { $quote = $c; }
        elsif ($c eq "#" && ($i == 0 || substr($b, $i - 1, 1) =~ /\s/)) { $comment = 1; next; }
        $clean .= $c;
      }
      $CLEAN = $clean;
      my ($position, $quoted, $launcher) = (1, 0, 0);
      while ($clean =~ /([;&|({`"\x27\n])|([^\s;&|({`"\x27\n]+)/g) {
        if (defined $1) { $position = 1; $launcher = 0; $quoted = !$quoted if $1 eq chr(39) || $1 eq q{"}; next; }
        my $w = $2;
        return 1 if ($position || $quoted || $launcher) && $w =~ m{^(?:[^\s:]+/)?(?:ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen|parallel-ssh|pssh|pscp|prsync|pslurp|pnuke|pdsh|pdcp|clush|dsh|rsh|remsh|mssh|cssh|csshx|assh)(?:$|[)\\])};
        next if $position && ($w =~ /^[A-Za-z_]\w*=/ || $w =~ /^-/ || $w =~ /^\d+$/);
        $position = $w =~ /^(?:then|do|else|if|while|until|exec|sudo|env|command|nohup|time|timeout|nice|xargs|watch|sshpass)$/;
        $launcher = 1 if $position;
      }
      return 0;
    }
    my %runb = map { $_ => 1 } qw(bash sh zsh ksh dash source . exec xargs parallel nohup sudo env time timeout);
    # Positions that filter does not know: a case arm, elif, !, a prefix command, a function of the script that runs its
    # arguments ("$@" or $* as a command, not in what it prints or looks up). Here the
    # delete must stand on the same line already, and the client must have an argument of its own.
    my $client = qr{(?:[^\s;&|()]*/)?(?:ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen|parallel-ssh|pssh|pscp|prsync|pdsh|clush)(?=\s+[^\s;&|)])};
    my $between = qr{(?:(?:!|sudo|doas|env|exec|command|nohup|time|timeout|nice|[A-Za-z_]\w*=\S*|-\S+|\d+\w?)\s+){0,8}};
    my $runs = qr~(?:^|[;&|({!]|\b(?:then|do|else|if|elif|while|until)\s)\s*(?:(?:exec|eval|command(?:\s+-p)?|(?:sudo|env|time|nohup|nice|timeout|gtimeout|caffeinate)(?:\s+(?:-[ugnk]\s+[\w.-]+|-\S+|\d+\w?|\w+=\S*)){0,6}|(?:ba|z|da|k)?sh\s+-\w*c)\s+){0,4}[\x27"]?\$\{?[\@*]~m;
    my $prefix = "caffeinate|gtimeout|doas|ionice|stdbuf|setsid|chronic|unbuffer|chrt|taskset|torsocks|torify|proxychains4?|systemd-run|coproc|parallel|flock|op";
    sub hits_new {
      my @runs;
      while ($CLEAN =~ /(?:^|[;&|{}])[ \t]*(?:function\s+)?([A-Za-z_][\w.-]*)\s*\(\s*\)\s*(?=([{(].{0,3000}))/gms) {
        my ($name, $body) = ($1, $2);
        $body = $1 if $body =~ /\A([^\n]*[})])[ \t]*(?:[;&|\n]|\z)/ || $body =~ /\A(.*?\n[ \t]*[})])/s;
        push @runs, quotemeta $name if $body =~ /$runs/;
      }
      my $names = join("|", $prefix, @runs);
      for my $l (split /\n/, $CLEAN) {
        next unless $l =~ /(?<![\w.-])(?:rm|rmdir|srm|shred|rimraf)(?![\w.-])|unlink|delet|remov|rmtree|--del|clean|zip/;
        return 1 if $l =~ /(?:\)|(?<![\w-])elif\s|(?<![\w=!])!\s)\s*$between$client/;
        for my $c (split /[;&|()]/, $l) { return 1 if $c =~ /(?<![\w.\/-])(?:$names)(?=\s)/ && substr($c, $+[0]) =~ /\s$client/; }
      }
      return 0;
    }
    sub runnable { my ($p, $prev, $w) = @_; $prev = "" unless defined $prev; $prev =~ s{.*/}{}; return 1 if $runb{$prev} || $p =~ /\.(?:sh|bash|zsh|ksh|dash|command)$/; return ($w =~ m{[/\$]} && -x $p) ? 1 : 0; }
    sub cands {
      my ($x) = @_; my @out;
      for my $e0 (xps($x)) {
        my @es = ($e0 =~ m{^(?:\$PWD|\$\{PWD\}|~\+)(?=/|$)}) ? map { (my $t = $e0) =~ s{^(?:\$PWD|\$\{PWD\}|~\+)}{$_}; $t } @bases : ($e0);
        for my $e (@es) {
          my $p = xp($e);
          next unless defined $p && length($p) && $p !~ /^-/;
          for my $q ($p =~ m{^/} ? ($p) : map { "$_/$p" } @bases) {
            if ($q =~ /[*?\[]/) { my @g = bsd_glob($q); splice(@g, 20) if @g > 20; push @out, @g; } else { push @out, $q; }
          }
        }
      }
      return @out;
    }
    my ($seen, $stats) = (0, 0);
    my $lists = $text =~ /\b(?:xargs|parallel)\b|\bwhile\s+(?:IFS=\S*\s+)?read\b/;
    for my $n (0 .. $#all) {
      for my $p (cands($all[$n])) {
        if (++$stats > 20000) { print ""; exit 0; }
        my $b = body($p); next unless defined $b;
        my $run = runnable($p, $n ? $all[$n - 1] : "", $all[$n]);
        next unless $run || $lists;
        if (++$seen > 400) { print ""; exit 0; }
        if ($run && hits($b)) { print substr($b, 0, 3000); exit 0; }
        $new = $b if $run && !defined $new && hits_new();
        my @ws = split(" ", $b); splice(@ws, 200) if @ws > 200;
        for my $m (0 .. $#ws) {
          for my $q (cands($ws[$m])) {
            if (++$stats > 20000) { print ""; exit 0; }
            my $c = body($q); next unless defined $c && runnable($q, $m ? $ws[$m - 1] : "", $ws[$m]);
            if (++$seen > 400) { print ""; exit 0; }
            if (hits($c)) { print substr($c, 0, 3000); exit 0; }
            $new = $c if !defined $new && hits_new();
          }
        }
      }
    }
    if (defined $new) { print substr($new, 0, 3000); exit 3; }
    exit 1;
  ' 2>/dev/null)
}
_RD_PROBE=0; _RD_FILEHIT=0; _RD_NEW=0
case $_TE in
  *ssh*|*ftp*|*rsync*|*tmux*|*mosh*|*screen*|*scp:*|*pdsh*|*pdcp*|*clush*|*rsh*|*remsh*|*dsh*) _RD_REMOTE=1 ;;
  *sh*|*/*|*source*|*'. '*)
    if [ "$_RD_LITERAL" = 1 ]; then :
    elif command -v perl &>/dev/null; then
      _rd_local_script_has_transport && _RD_FOUND=0 || _RD_FOUND=$?
      case $_RD_FOUND in 0|3) _RD_REMOTE=1; _RD_FILEHIT=1; [ "$_RD_FOUND" = 0 ] || _RD_NEW=1 ;; esac
    else
      _RD_PROBE=1
    fi ;;
esac
# ---- approval settings: the same text in both guards that ask, a test compares them ----
# MEGAVIBE_APPROVAL_AWAY=deny and MEGAVIBE_APPROVAL_VERDICT=1 are opt-in (README, "Refuse instead of asking"). The finished question
# is given to _approval_print. What that adds runs in a subshell; if it fails in any way, the question is
# printed as it is.
# _approval_bounded SECONDS SCRIPT: runs it with python3 in its own process group, which is ended when the script
# ends or at the deadline. Input and output go through unnamed files: a process left behind would keep a pipe open.
# Not run: a script inside the project (by device and inode; the account's home directory is no project).
_approval_bounded() {
  PERL5OPT='' PERL5LIB='' /usr/bin/perl -MCwd=realpath,getcwd -e 'my ($t, $s) = @ARGV; my $p;
    $SIG{ALRM} = sub { kill "KILL", -$p, $p if $p; exit 124 }; alarm $t;
    sub up { my ($d, @r) = (realpath($_[0]) || exit 125); while (1) { my @i = stat $d; push @r, "$i[0]:$i[1]"; last if $d eq "/"; $d =~ s{/[^/]*$}{} ; $d = "/" if $d eq "" } @r }
    my %home = map { $_ => 1 } up((getpwuid $<)[7]); my %project;
    for my $d (getcwd(), $ENV{CLAUDE_PROJECT_DIR} || ()) { my $i = (up($d))[0]; $project{$i} = 1 unless $home{$i} }
    exit 125 if grep { $project{$_} } up($s);
    open(my $in, "+>", undef) && open(my $out, "+>", undef) or exit 124;
    { local $/; my $all = <STDIN>; print $in $all if defined $all } seek($in, 0, 0) or exit 124;
    defined($p = fork) or exit 124;
    if (!$p) { setpgrp(0, 0); open(STDIN, "<&", $in) && open(STDOUT, ">&", $out) or exit 124; exec "python3", "-I", $s; exit 127 }
    waitpid($p, 0); my $rc = $?; alarm 0; kill "KILL", -$p; exit 124 if $rc & 127;
    seek($out, 0, 0); read($out, my $text, 65536); print $text; exit($rc >> 8)' "$@"
}
_approval_answer() {    # $1: the question, as the JSON this hook prints
  local out scripts=$HOME/.megavibe/scripts ask='"permissionDecision": "ask"' reason='"permissionDecisionReason": "' head rest
  case "$scripts" in /*) ;; *) return ;; esac
  case "$1" in *"$ask"*"$reason"*) ;; *) return ;; esac
  head=${1%%"$reason"*} rest=${1#*"$reason"}      # the key comes before any text that could hold its name
  if [ "${MEGAVIBE_APPROVAL_AWAY:-}" = deny ]; then
    out=$(printf '%s' "$INPUT" | _approval_bounded 6 "$scripts/attendance.py")
    if [ $? = 1 ] && [[ "$out" == *[![:space:]]* ]]; then      # 1 with a reason; an interpreter that fails says nothing
      printf '%s"permissionDecision": "deny"%s%s%s%s' "${head%%"$ask"*}" "${head#*"$ask"}" "$reason" "$_APPROVAL_AWAY" "$rest"
      return
    fi
  fi
  [ "${MEGAVIBE_APPROVAL_VERDICT:-}" = 1 ] || return
  local LC_ALL=C one='^(yes|no|unsure) ([] !#-[^-~]|\\u[0-9a-f]{4})+$'      # nothing that could end the JSON string
  out=$(printf '%s\0%s' "$INPUT" "$1" | _approval_bounded 12 "$scripts/approval-verdict.py") || return
  [ "${#out}" -le 2000 ] && [[ "$out" =~ $one ]] || return
  case "$out" in      # a "no" is only a description: the guard asks because it could not see everything
    no\ *) out=": ${out#no }" ;;
    *) out=". Destructive: ${out%% *}. ${out#* }" ;;
  esac
  printf '%s%sA model%ss reading, not a check%s\\n%s' "$head" "$reason" "'" "$out" "$rest"
}
_APPROVAL_AWAY='Refused, because nobody is there to approve it: do not retry it or try another spelling, record it as an open decision for the user and continue with other work (files on a remote host can be moved to a quarantine directory there instead of deleted).\n'
_approval_print() {
  local answer
  answer=$(_approval_answer "$1" 2>/dev/null)
  case "$answer" in
    '{'*'"permissionDecision": "ask"'*'}'|'{'*'"permissionDecision": "deny"'*'}') printf '%s\n' "$answer" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
# ---- end of approval settings ----
_rd_remote_ask() {    # $1: host<TAB>finding<TAB>paths; $2: optional parser failure
  if [ -z "${_RD_PLAIN:-}" ] && { [ "${MEGAVIBE_APPROVAL_AWAY:-}" = deny ] || [ "${MEGAVIBE_APPROVAL_VERDICT:-}" = 1 ]; }; then
    _approval_print "$(_RD_PLAIN=1; _rd_remote_ask "$@")"
    exit 0
  fi
  # This formatter never decides whether to ask. It describes the recognised facts,
  # keeping a short explanation separate from the detailed findings and command.
  local shown=$COMMAND
  if [ "${#shown}" -gt 3000 ]; then shown="${shown:0:3000} [CUT: command INCOMPLETE]"; fi
  printf '%s' "$1" | jq -Rs --arg command "$shown" --arg context "${_RD_CONTEXT:-$shown}" --arg failure "${2:-}" --arg recognised "${_RD_TOOL:-}" '
    def safe: gsub("[[:cntrl:]\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2060-\u206f]"; " ");
    def short: safe | if length > 120 then .[0:120] + "..." else . end;
    def deletion: test("^(rm|rmdir|unlink|shred|srm|find |fd |git |rsync |sftp |lftp |tar |zip |awk command:|sed command:|trap:)|code that deletes") and (test("cannot read|could not|unresolved|INCOMPLETE") | not);
    def hint($pattern; $key): ([ $context | scan($pattern) ][0][$key] // "");
    (split("\n") | map(split("\t")) | map(select(length >= 2))) as $rows |
    ($rows | map(select((.[1] | startswith("the whole") | not) and .[1] != "tmux target" and .[1] != "screen target"))) as $facts |
    ($facts | sort_by(if .[1] | deletion then 0 else 1 end)) as $facts |
    ($facts[0] // ["?", "unresolved command", ""]) as $first |
    (hint("(?:^|[^a-zA-Z0-9_.-])(autossh|ssh|mosh|sftp|lftp|rsync|tmux|screen)(?:\\s|$)"; 0)) as $tool |
    (if $recognised != "" then $recognised
     elif any($rows[]; .[1] == "tmux target") then "tmux"
     elif any($rows[]; .[1] == "screen target") then "screen" elif $tool == "" then "remote connection" else $tool end) as $transport |
    (if $first[0] != "?" then $first[0]
     else hint("(?:ssh|autossh|mosh|sftp)\\s+([a-zA-Z0-9_@.][a-zA-Z0-9_@.:-]*)(?:\\s|$)"; 0) end | short) as $host |
    (if $host == "" then "an unresolved host" else $host end) as $host |
    (($rows | map(select(.[1] == "tmux target" or .[1] == "screen target")) | .[0][2]) //
     # an option word of a tmux or screen command, never a "-t" inside another word, a path or quoted text;
     # a continuation line and an escaped character belong to the command
     hint("(?:^|[^a-zA-Z0-9_.-])(?:tmux(?=(?:[ \\t]|\\\\\\n))(?:[^;&|\\n\u0027\"\\\\]|\\\\(?:.|\\n)|\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\(?:.|\\n))*\")*?[ \\t](?:\\\\\\n)*-t(?:[ \\t]|\\\\\\n)*|screen(?=(?:[ \\t]|\\\\\\n))(?:[^;&|\\n\u0027\"\\\\]|\\\\(?:.|\\n)|\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\(?:.|\\n))*\")*?[ \\t](?:\\\\\\n)*-S(?:[ \\t]|\\\\\\n)+)([^\\s;]+)"; 0) | short) as $pane |
    ($rows | map(.[1]) | join(" ")) as $findings |
    ($first[2] // "" | short) as $paths |
    (if $failure != "" then
       "Parser unavailable: could not check what this " + $transport + " command" +
       (if $transport == "tmux" or $transport == "screen" then " sends" else " to " + $host + " deletes" end) + "."
     elif $first[1] == "code that deletes (local script lexical floor)" then
       "Runs a local script that sends a delete through " + $transport + "; the destination may have no Trash."
     elif ($first[1] | deletion) and ($transport == "tmux" or $transport == "screen") then
       "Sends keystrokes to " + $transport + " window " + (if $pane == "" then "with an unresolved target" else $pane end) + " that include a delete."
     elif ($first[1] | test("^(rm|rmdir|unlink|shred|srm)( |$)")) and ($transport != "tmux" and $transport != "screen") then
       "Deletes " + (if $paths == "" then "files" else $paths end) + " on " + $host + " over " + $transport + ", which has no Trash."
     elif ($first[1] | deletion) and ($transport != "tmux" and $transport != "screen") then
       if $first[1] | startswith("rsync") then
         "Transfers files over rsync and deletes files at " + $paths + " on " + $host + ", which has no Trash."
       else "Deletes files on " + $host + " over " + $transport + ", which has no Trash. The recognised operation is " + ($first[1] | short) + "." end
     elif $findings | contains("shell function") then
       "Defines a shell function alongside " + $transport + "; what it sends to " + $host + " could not be resolved."
     elif $findings | contains("shell alias") then
       "Defines a shell alias alongside " + $transport + "; what it sends to " + $host + " could not be resolved."
     elif $findings | contains("command held in shell variable") then
       "Runs a " + ($first[1] | short) + "; the command could not be resolved."
     elif ($findings | contains("a local script cannot read")) and ($findings | contains("working directory changed") | not) then
       "Runs a local script whose content could not be read; the remote operations could not be resolved."
     elif $findings | contains("working directory changed") then
       "Runs a script through " + $transport + " to " + $host + "; the working directory changed, so the script path could not be resolved."
     elif ($findings | contains("cannot read")) and ($transport == "tmux" or $transport == "screen") then
       "Sends keystrokes to " + $transport + " window " + (if $pane == "" then "with an unresolved target" else $pane end) + "; the script\u0027s content could not be read."
     elif $findings | contains("cannot read") then
       "Runs a script on " + $host + " over " + $transport + "; the script\u0027s content could not be read."
     elif $findings | contains("decode") then
       "Sends keystrokes to " + $transport + " window " + (if $pane == "" then "with an unresolved target" else $pane end) + "; the keystrokes could not be decoded."
     elif ($transport == "tmux" or $transport == "screen") and ($findings | contains("resolved")) then
       "Sends input to " + $transport + " window " + (if $pane == "" then "with an unresolved target" else $pane end) + "; the input could not be resolved."
     elif $findings | test("a shell (reads|runs|is given)") then
       "Runs a shell on input the guard cannot read (a substitution, a pipe or xargs) while a remote connection is reachable from this line; what it sends could not be checked."
     elif $findings | test("parse|recursion|resolved|nested|INCOMPLETE") then
       "Uses " + $transport + " to " + $host + "; " +
       (if $findings | test("recursion|nested") then "the commands are too deeply nested to check"
        elif $findings | contains("parse") then "the command could not be parsed"
        else "part of the command could not be resolved" end) + "."
     elif $findings | contains("tmux input") then
       "Sends keystrokes to tmux window " + (if $pane == "" then "with an unresolved target" else $pane end) + " that include a delete."
     elif $findings | contains("screen input") then
       "Sends keystrokes to screen window " + (if $pane == "" then "with an unresolved target" else $pane end) + " that include a delete."
     elif $first[1] | test("^(rm|rmdir|unlink|shred|srm)( |$)") then
       "Deletes " + (if $paths == "" then "files" else $paths end) + " on " + $host + " over " + $transport + ", which has no Trash."
     elif $first[1] | startswith("rsync") then
       "Transfers files over rsync and deletes files at " + $paths + " on " + $host + ", which has no Trash."
     else "Deletes files on " + $host + " over " + $transport + ", which has no Trash. " +
       "The recognised operation is " + ($first[1] | short) + "."
     end) as $summary |
    ($rows | map("- on " + (.[0] | safe) + ": " + (.[1] | safe) +
                  (if (.[2] // "") == "" then "" else ": " + (.[2] | safe) end)) | join("\n")) as $details |
    ($summary + "\n" +
     (if $details | length > 16000 then $details[0:16000] + "\n[CUT: findings INCOMPLETE]" else $details end) +
     "\nCommand: " + ($command | safe | if length > 3000 then .[0:3000] + " [CUT: command INCOMPLETE]" else . end)) |
    {hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: .}}
  ' 2>/dev/null || printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"Uses a remote connection; the command could not be checked or its details displayed."}}'
  exit 0
}
# The parser-independent floor reads only literal candidate paths. jq is already
# required by this hook; awk keeps comment stripping linear even for large files.
_rd_script_floor() {
  local word prev='' base="${_TRASH_CWD:-.}" path first hit position=1 operand=0 candidate skip=0
  while IFS= read -r word; do
    case "$word" in
      ';'|'&&'|'||'|'|'|'(' | ')') prev=''; position=1; operand=0; continue ;;
    esac
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    if [ "$prev" = cd ]; then
      case "$word" in --|-[PLe]*) continue ;; esac
    fi
    candidate=$((position + 2 * operand))
    if [ "$position" = 1 ]; then
      case "${word##*/}" in
        bash|sh|zsh|dash|ksh|source|.) operand=1; position=0; prev=$word; continue ;;
        sudo|env|exec|command|nohup|time) prev=$word; continue ;;
        *=*) prev=$word; continue ;;
        -u|-g|-C|-h|-p|-n|-s|-k) skip=1; continue ;;
        -*) continue ;;
        *) operand=0 ;;
      esac
    fi
    position=0
    case "$word" in -*) ;; *) operand=0 ;; esac
    case "$word" in
      '~/'*) word="$HOME/${word:2}" ;;
      '$HOME/'*) word="$HOME/${word:6}" ;;
      '${HOME}/'*) word="$HOME/${word:8}" ;;
      '$PWD/'*) word="$base/${word:5}" ;;
      '${PWD}/'*) word="$base/${word:7}" ;;
    esac
    case "$word" in *'$'*|*'`'*|*'*'*|*'?'*|*'['*)
      [ "$prev" != cd ] || base=''
      prev="$word"; continue ;;
    esac
    case "$word" in /*) path=$word ;; *) path="$base/$word" ;; esac
    if [ "$prev" = cd ]; then
      if [ -n "$base" ] && [ -d "$path" ]; then base=$path; else base=''; fi
      prev=''; continue
    fi
    if [ "$candidate" -gt 0 ] && [ -n "$base" ] && [ -f "$path" ] && [ -r "$path" ]; then
      if [ "$candidate" -lt 2 ]; then
        case "$word" in */*) [ -x "$path" ] || { prev="$word"; continue; } ;;
          *) prev="$word"; continue ;; esac
      fi
      # Do not scan executable binaries as shell text.
      if head -c 256 "$path" | jq -Rse 'contains("\u0000")' >/dev/null 2>&1; then
        prev=$word; continue
      fi
      IFS= read -r first < "$path" || true
      case "$first" in '#!'*)
        [[ "$first" =~ (bash|sh|zsh|dash|ksh|fish|csh)([[:space:]]|$) ]] || { prev="$word"; continue; } ;;
      esac
      hit=$({ head -c 1048576 "$path"; printf '\n'; } | awk '
        function whole(s, words) { return s ~ ("(^|[^[:alnum:]_.-])(" words ")([^[:alnum:]_.-]|$)") }
        function inspect(s,    t,n,a,i,last,src,dst) {
          t="ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen|parallel-ssh|pssh|pscp|prsync|pslurp|pnuke|pdsh|pdcp|clush|dsh|rsh|remsh|mssh|cssh|csshx|assh"
          if (!whole(s,t)) return
          if (!(whole(s,"rm|rmdir|unlink|shred|srm|rimraf|rmtree|remove_tree|removeSync|emptyDirSync|unlinkSync|rmSync|rmdirSync|-delete|--remove-files|--remove-source-files|--remove-sent-files|--del|--delete(-before|-during|-delay|-after|-excluded|-missing-args)?") ||
                s ~ /(os|Deno|File|FileUtils|fs|shutil)\.(remove|unlink|rmdir|removedirs|rm|delete|rmtree)/ ||
                s ~ /\.(unlink|rmdir)\(/ ||
                (whole(s,"git") && whole(s,"clean|worktree[[:space:]]+remove")) ||
                (whole(s,"zip") && whole(s,"--move|-[[:alnum:]]*m[[:alnum:]]*")) ||
                (whole(s,"sftp|lftp") && whole(s,"delete|mdelete|mrm|mrmdir")) ||
                (s ~ /(^|[^[:alnum:]_.\/-])\/[[:alnum:]_-]+[[:space:]]/ && whole(s,"remove|delete|reset-configuration|erase|format")) || s ~ /:delete/)) return
          # Plain rsync copies and pulls can delete only on the local side.
          if (s ~ /^[[:space:]]*([^[:space:]:]+\/)?rsync[[:space:]]/ && s !~ /[$`;&|(){}"\047]/) {
            n=split(s,a,/[[:space:]]+/); last=""; src=0; dst=0
            for(i=1;i<=n;i++) if(a[i] !~ /^-/ && a[i] != "") {src=src || last ~ /:/; last=a[i]}
            dst=last ~ /:/
            if (!(s ~ /--del/ && dst) && !(s ~ /--remove-(source|sent)-files/ && src)) return
          }
          match(s,"(^|[^[:alnum:]_.-])(" t ")([^[:alnum:]_.-]|$)")
          t=substr(s,RSTART,RLENGTH); sub(/^[^[:alnum:]_]/,"",t); sub(/[^[:alnum:]_-]$/,"",t)
          print t; exit
        }
        { sub(/\r$/, ""); pending=pending $0
          if (pending ~ /\\$/) {sub(/\\$/, "", pending); next}
          clean=""; escape=0
          for(i=1;i<=length(pending);i++) {
            c=substr(pending,i,1)
            if(escape) escape=0
            else if(c=="\\" && quote!="\047") escape=1
            else if(quote!="") {if(c==quote) quote=""}
            else if(c=="\047" || c=="\"") quote=c
            else if(c=="#" && (i==1 || substr(pending,i-1,1) ~ /[[:space:]]/)) break
            clean=clean c
          }
          inspect(clean); pending=""
        }
      ')
      if [ -n "$hit" ]; then
        _RD_TOOL=$hit
        _rd_remote_ask "?"$'\t'"code that deletes (local script lexical floor)"$'\t'"$word"
      fi
    fi
    case "$word" in -c|--command) operand=0 ;; esac
    prev=$word
  done < <(printf '%s' "$COMMAND" | jq -Rrs '
    scan("(?:[^\\s;|&()\"\u0027]+|\"[^\"]*\"|\u0027[^\u0027]*\u0027)+|&&|\\|\\||[;|()]") |
    gsub("[\"\u0027]"; "")' 2>/dev/null)
}
if ! command -v python3 &>/dev/null; then
  _rd_script_floor
fi
if ! command -v python3 &>/dev/null && [ "$_RD_REMOTE" = 1 ] && [ "$_RD_FILEHIT" = 0 ]; then
  _rd_remote_ask "?"$'\t'"parser unavailable; analysis INCOMPLETE" "missing"
fi
if command -v python3 &>/dev/null && [ "$_RD_LOCAL$_RD_REMOTE$_RD_PROBE" != 000 ]; then
  # Still launch Python and require CHECKED, so parser failures retain the typed
  # rule. A single literal message needs no shell tokenization or script scan.
  if [ "$_RD_LITERAL" = 1 ]; then
    _RD_PY=$'import sys\nORIG = sys.stdin.read()\nprint("CHECKED")'
  else
  # A descriptor-backed read avoids Bash reading the large parser one byte at a time.
  exec 3<<'PY'
import ipaddress, os, re, shlex, signal, sys

# Coarse on purpose. Six review rounds of finer checks here each found new spellings, so
# this reads the command TEXT and blocks on co-occurrence. Heredoc bodies count only when a
# shell or interpreter consumes them (a commit message written through `cat <<EOF` is
# prose); quoted text counts only when a shell, eval, trap, env -S, parallel or awk runs it.
# A pathological input that makes the patterns slow is blocked, never let through.
LOCAL, REMOTE = os.environ.get("RD_LOCAL", "1") == "1", os.environ.get("RD_REMOTE") == "1"
# Exit nonzero on timeout so the shell uses the same fail-closed fallback as
# a missing or broken parser. No partially emitted findings count as success.
def timed_out(*_):
    if REMOTE: sys.exit(124)
    print("L\ta command too complex to check (guard timed out)")
    sys.exit(0)
signal.signal(signal.SIGALRM, timed_out)
signal.alarm(2)

ORIG = sys.stdin.read()

INTERP_W = r"(?:python[0-9.]*|pypy[0-9.]*|node|nodejs|deno|bun|perl|ruby|php|lua|osascript|awk|gawk|mawk)"
SHELL_W = r"(?:sh|bash|zsh|dash|ksh|tcsh|csh|fish|eval|trap|parallel|source|awk|gawk|mawk)"   # not xargs: it runs no shell
INTERP = re.compile(r"(^|[^\w.-])" + INTERP_W + r"(?![\w/-])")          # python/ is a directory
SHELLISH = re.compile(r"(^|[^\w.-])" + SHELL_W + r"(?![\w/-])|\benv\s+(?:-\S+\s+)*(?:-S|--split-string)")
DEL_API = re.compile(
    r"shutil\.rmtree|\brmtree\b|remove_tree|\brimraf\b|\bremoveSync\b|\bemptyDirSync\b"
    r"|\bos\.(remove|unlink|rmdir|removedirs)\b|\.unlink\(|\.rmdir\("
    r"|\b(unlinkSync|rmSync|rmdirSync)\b|\bfs(\.promises)?\.(rm|unlink|rmdir)\s*\(|Deno\.remove"
    r"|FileUtils\.(rm|remove)|File\.(delete|unlink)|\bunlink\s*[\s(]|\brmdir\s*[\s(]"
    r"|[\x27\"](/usr/bin/|/bin/)?rm[\x27\"]\s*[,\]]|[\x27\"`]\s*(/usr/bin/|/bin/)?rm(\s|[\x27\"`]|$)"
    r"|\bsystem\s*\([^)]*\brm\b|array_map\s*\(\s*[\x27\"]unlink"
    r"|\bfrom\s+(os|shutil|pathlib)\s+import\b[^\n;]*(\b(remove|unlink|rmdir|removedirs|rmtree)\b|\*)"
    r"|__import__\(\s*[\x27\"](os|shutil)[\x27\"]\s*\)\s*\.\s*(remove|unlink|rmdir|removedirs|rmtree)"
    r"|getattr\(\s*(os|shutil)\s*,\s*[\x27\"](remove|unlink|rmdir|removedirs|rmtree)"
    r"|(fs|fs/promises|fs-extra)[\x27\"].*?\b(rm|unlink|rmdir|remove|emptyDir)\s*\("
    r"|\)\s*\.\s*(rm|rmSync|unlink|unlinkSync|rmdir|rmdirSync)\s*\(", re.S)
RM_WORD = r"(?<![\w.-])\\?rm(?![\w.-])"


def scan_line(line, st):
    """(the line without a comment, the quote state at its end, outside[i] per kept char).
    The state (open quote, stack of enclosing quotes) is carried from the previous command
    line, so a `#` inside a multi-line string is not a comment; `#` inside ${...} is not one
    either. A $( ) inside double quotes starts afresh: `"$(cat <<'EOF'` opens a real heredoc."""
    q, stack = st
    stack = list(stack)
    outside, i, brace = [], 0, 0
    while i < len(line):
        c = line[i]
        if q == "\x27":
            outside.append(False); q = None if c == "\x27" else q; i += 1; continue
        if q == "\"":
            if c == "\\" and i + 1 < len(line):
                outside += [False, False]; i += 2; continue
            if c == "$" and line[i + 1:i + 2] == "(":
                stack.append(["\"", 0]); q = None
                outside += [True, True]; i += 2; continue
            outside.append(False); q = None if c == "\"" else q; i += 1; continue
        if stack and c == "(":
            stack[-1][1] += 1
        elif stack and c == ")":
            if stack[-1][1] == 0:
                q = stack.pop()[0]; outside.append(True); i += 1; continue
            stack[-1][1] -= 1
        if c == "\\":
            outside += [True] * min(2, len(line) - i); i += 2; continue
        if c in "\x27\"":
            q = c; outside.append(False); i += 1; continue
        if c == "$" and line[i + 1:i + 2] == "{":
            brace += 1
        elif c == "}" and brace:
            brace -= 1
        elif c == "#" and not brace and (i == 0 or line[i - 1] in " \t;&|()"):
            return line[:i], (q, stack), outside      # a comment ends the line, a trailing \ included
        outside.append(True); i += 1
    return line, (q, stack), outside


def split_heredocs(text):
    """(command lines, executed heredoc bodies, substitutions in prose heredoc bodies)."""
    out, exe, subs, pending, q = [], [], [], [], (None, [])
    rows = text.split("\n")
    for n, line in enumerate(rows):
        if pending:
            marker, runs, expands = pending[0]
            if line.strip() == marker:
                pending.pop(0)
            elif runs:
                exe.append(line)
            elif expands:
                subs.extend(substitutions(line, heredoc=True))
            continue
        line, q, outside = scan_line(line, q)
        out.append(line)
        for m in re.finditer(r"(?<!<)<<(?!<)-?\s*(\\?[\x27\"]?)([^\s;|&<>()\x27\"]+)[\x27\"]?", line):
            if not outside[m.start()]:          # "a << Q" inside quotes is not a heredoc
                continue
            # Only a real heredoc if a LATER line is exactly the marker (as rm-to-trash.sh
            # checks): `$((1 << SHIFT))` or "a << b" in a message must not swallow what follows.
            if not any(r.strip() == m.group(2) for r in rows[n + 1:]):
                continue
            # The consumer may come before `<<` or after it (`cat <<EOF | bash`, `<<EOF bash`),
            # or on the line after the terminator when this line ends in a pipe: then assume it runs.
            u = unquoted(line)
            runs = bool(re.search(r"(^|[^\w.-])(" + SHELL_W + r"|" + INTERP_W + r")(?![\w-])", u)) or u.rstrip().endswith("|")
            pending.append((m.group(2), runs, not m.group(1)))
    return "\n".join(out), "\n".join(exe), subs


def quoted_mask(text, single_only=False):
    """inside[i]: whether text[i] sits inside a quoted string. A backslash-escaped quote
    (don\'t) opens nothing. single_only: only single quotes, the ones that stop $( )."""
    inside = [False] * len(text)
    for m in re.finditer(r"\\.|\x27[^\x27]*\x27|\"(?:[^\"\\]|\\.)*\"", text):
        if m.group(0)[0] == "\\" or (single_only and m.group(0)[0] == "\""):
            continue
        for k in range(m.start() + 1, m.end() - 1):
            inside[k] = True
    return inside


def unquoted(text):
    """The text with quoted strings blanked: what the shell itself parses as words. A quoted
    option word ('-delete', "-fd") is still that option, so it is kept, unquoted."""
    t = re.sub(r"([\x27\"])(-[\w-]+)\1", r"\2", text)
    t = re.sub(r"\x27[^\x27]*\x27", "\x27\x27", t)
    return re.sub(r"\"(?:[^\"\\]|\\.)*\"", "\"\"", t)


def substitutions(text, heredoc=False):
    """$( ) and backtick bodies outside single quotes: they run even inside double quotes.
    In an unquoted heredoc body quotes are plain characters, so nothing is masked there."""
    # single-quoted text blanked at the SAME length, so positions still index the original
    nosq = text if heredoc else re.sub(r"\x27[^\x27]*\x27", lambda m: "\x27" + " " * (len(m.group(0)) - 2) + "\x27", text)
    found, i = [], 0
    while True:
        i = nosq.find("$(", i)
        if i < 0: break
        d, j = 1, i + 2
        while j < len(nosq) and d:
            d += {"(": 1, ")": -1}.get(nosq[j], 0); j += 1
        found.append(text[i + 2:j - 1]); i += 2      # the ORIGINAL text: quoted programs inside stay readable
    found += [text[m.start(1):m.end(1)] for m in re.finditer(r"(?<!\\)`([^`]*)`", nosq)]   # \` is a literal backtick
    return found


CMDPOS = (r"(?:^|[;&|(`\n{!\x27\"]|\$\(|\b(?:if|elif|while|until|then|do|else|xargs|exec|env|sudo|doas|nohup|time|command|builtin|nice|ionice|timeout|stdbuf|caffeinate|arch|xcrun)\s+(?!\s)(?:-\S+\s+(?!\s)(?:[^-\s]\S*\s+(?!\s))?)*|\s-(?:exec|execdir|ok|okdir)\s+(?!\s))"
          r"[ \t]*(?:\w+=\S*\s+(?!\s)|\d*[<>]+&?\d*[^\s;|&()<>]*\s+(?!\s))*(?:\S*/)?")


def git_clean_forced(args):
    """True unless a dry run: `git -c clean.requireForce=false clean -d` deletes without -f."""
    w, force, dry, i = (args.split() if isinstance(args, str) else list(args)), False, False, 0
    while i < len(w):
        x = w[i]
        if x == "--": break
        if x == "-e" or (len(x) > 2 and "--exclude".startswith(x)): i += 2; continue
        if x.startswith("--"):                       # git accepts any unambiguous prefix: --f, --for
            force |= len(x) > 2 and "--force".startswith(x); dry |= len(x) > 2 and "--dry-run".startswith(x)
            i += 1; continue
        if x.startswith("-"):
            step = 1
            for k, ch in enumerate(x[1:]):          # a short cluster, left to right
                if ch == "e":                        # -e takes the rest of the word, or the next word
                    step = 2 if k == len(x) - 2 else 1
                    break
                force |= ch == "f"; dry |= ch == "n"
            i += step; continue
        i += 1
    return not dry


WT_MSG = ("git worktree remove --force (it deletes the worktree's uncommitted, untracked and ignored files for good, "
          "outside the Trash; run git status --porcelain --ignored there, commit or move what matters, then "
          "rm -r <worktree>, which goes to the Trash, and git worktree prune)")
# git's global options that take a separate value; the other leading -x/--x words are flags or --opt=value.
GIT_VAL = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix", "--exec-path", "--attr-source"}
SUDO_VAL = {"-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U", "-r", "-t",
            "--user", "--group", "--host", "--prompt", "--chdir", "--chroot"}
XARGS_VAL = {"-n", "-I", "-d", "-E", "-L", "-P", "-s", "-a", "-J", "-R", "-S"}
KEYWORDS = {"!", "{", "}", "if", "then", "else", "elif", "do", "while", "until"}
PUNCT = set("();&|<>")


def force_flag(args):
    """--force, any prefix of it from --f (git takes abbreviations), or a short cluster with f,
    before a `--`: after that every word is a path."""
    for x in args:
        if x == "--": return False
        if x.startswith("--"):
            if "--force".startswith(x.split("=")[0]): return True
        elif x.startswith("-") and "f" in x[1:]:
            return True
    return False


def git_reason(w):
    """Why the words after `git` delete for good, or None: skip the global options, then
    worktree remove / clean / rm."""
    i = 0
    while i < len(w):
        if w[i] in GIT_VAL: i += 2; continue
        if w[i].startswith("-"): i += 1; continue
        break
    if i >= len(w): return None
    sub, rest = w[i], w[i + 1:]
    if sub == "worktree":
        j = 0
        while j < len(rest) and rest[j].startswith("-") and rest[j] != "--": j += 1
        if j < len(rest) and rest[j] == "remove" and force_flag(rest[j + 1:]):
            return WT_MSG
    elif sub == "clean" and git_clean_forced(rest):
        return "git clean (anything but a dry run -n deletes)"
    elif sub == "rm" and force_flag(rest) and not any(len(x) > 2 and "--cached".startswith(x) for x in rest):
        return "git rm -f (drops uncommitted changes; plain git rm or git rm --cached is fine)"
    return None


class Cmd(list):
    """A simple command's words; .hs holds the texts of its here-strings (<<<)."""
    def __init__(self, *a):
        list.__init__(self, *a); self.hs = []


SHELL_NAMES = {"sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh"}


def cmd_words(text):
    """The simple commands of a shell text as word lists. posix shlex, like the guards above:
    quotes and backslashes are resolved, so "git", \\git and 'worktree' are the words they spell.
    Separators end a command; redirection operators and their targets (and a bare fd number
    before them) are dropped."""
    t = text.replace("\n", " ; ").replace("`", " ( ")
    try:
        lx = shlex.shlex(t, posix=True, punctuation_chars=True)
        lx.whitespace_split = True; lx.commenters = ""
        toks = list(lx)
    except ValueError:
        return None          # unbalanced quote, trailing backslash: the caller decides
    cmds, cur, skip, hs = [], Cmd(), False, False
    for tok in toks:
        if skip:
            skip = False
            if hs: cur.hs.append(tok); hs = False
            continue
        if tok and set(tok) <= PUNCT:
            if tok == "<<<":
                skip = hs = True         # a here-string: its text is what a shell would run
            elif ("<" in tok or ">" in tok) and not tok.endswith("("):
                if cur and cur[-1].isdigit(): cur.pop()
                skip = True
            else:
                cmds.append(cur); cur = Cmd()
            continue
        cur.append(tok)
    cmds.append(cur)
    return [c for c in cmds if c]


def command_start(w):
    """Index of the command word after VAR=value, keywords and the wrappers command, builtin,
    exec, env, sudo, nice, nohup, time and xargs (with their options); None if none."""
    i, n = 0, len(w)
    while i < n:
        x = w[i]; b = os.path.basename(x)
        if re.match(r"[A-Za-z_]\w*\+?=", x) or x in KEYWORDS: i += 1; continue
        if b in ("timeout", "gtimeout"):
            i += 1
            while i < n and w[i].startswith("-"):
                i += 2 if w[i] in ("-s", "--signal", "-k", "--kill-after") else 1
            i += 1                                  # the duration
            continue
        if b in ("xcrun", "arch"):                      # macOS tool selection: xcrun [-sdk X] git, arch -arm64 git
            i += 1
            while i < n and w[i].startswith("-"):
                if w[i] in ("-sdk", "--sdk", "-toolchain", "--toolchain", "-e"): i += 2
                elif b == "xcrun" and w[i] in ("--find", "-f", "--show-sdk-path", "--show-sdk-version"): return None
                else: i += 1
            continue
        if b in ("stdbuf", "caffeinate"):
            vals = {"stdbuf": ("-i", "-o", "-e"), "caffeinate": ("-t", "-w")}[b]
            i += 1
            while i < n and w[i].startswith("-"): i += 2 if w[i] in vals else 1
            continue
        if b in ("command", "builtin", "exec", "nohup", "time"):
            i += 1
            if b == "exec" and i < n and w[i] == "-a": i += 2       # exec -a NAME
            while i < n and w[i].startswith("-"):
                if b == "command" and re.match(r"-[A-Za-z]*[vV]", w[i]): return None    # a lookup, not a run
                i += 2 if b == "time" and w[i] in ("-o", "-f", "--output", "--format") else 1
            continue
        if b == "env":
            i += 1
            while i < n:
                if w[i] in ("-u", "-C", "-S", "-P", "--unset", "--chdir", "--split-string"): i += 2
                elif w[i].startswith("-") or re.match(r"[A-Za-z_]\w*=", w[i]): i += 1
                else: break
            continue
        if b in ("sudo", "doas", "nice", "xargs"):
            vals = {"nice": {"-n", "--adjustment"}, "xargs": XARGS_VAL}.get(b, SUDO_VAL)
            i += 1
            while i < n and w[i].startswith("-"):
                i += 2 if w[i] in vals else 1
            continue
        return i
    return None


def walk_reason(text, shell=False, depth=0):
    """git worktree remove --force, git clean, git rm -f in command position of `text`.
    With a shell in the call, a quoted word that holds a command line is walked too."""
    words = cmd_words(text)
    if words is None:
        # Not parsable as shell (bash itself may still run it): fail closed on the one
        # combination this gate exists for.
        if re.search(r"worktree", text) and re.search(r"\bremove\b", text) and re.search(r"(?<!\S)(?:--f\w*|-[A-Za-z]*f)(?!\S)", text):
            return WT_MSG
        return None
    for w in words:
        i = command_start(w)
        if i is not None and os.path.basename(w[i]) == "git":
            r = git_reason(w[i + 1:])
            if r: return r
        # find runs its -exec/-execdir/-ok/-okdir command itself: walk that command too, through
        # the same wrappers ({} stays an operand: git -C {} worktree ...)
        if i is not None and os.path.basename(w[i]) in ("find", "gfind"):
            for k in range(i + 1, len(w) - 1):
                if w[k] in ("-exec", "-execdir", "-ok", "-okdir"):
                    sub = [x for x in w[k + 1:] if x not in (";", "+")]
                    j = command_start(sub)
                    if j is not None and os.path.basename(sub[j]) == "git":
                        r = git_reason(sub[j + 1:])
                        if r: return r
        # a shell reads its here-string as a script: bash <<< 'git worktree remove --force x'
        if i is not None and os.path.basename(w[i]) in SHELL_NAMES and depth < 3:
            for x in w.hs:
                r = walk_reason(x, True, depth + 1)
                if r: return r
        if shell and depth < 3:
            for x in w:
                if " " in x and "git" in x:
                    r = walk_reason(x, True, depth + 1)
                    if r: return r
    return None


# xargs and the options before the command it runs (some take a value: -n 1, -I {}, -d ';').
XARGS_CMD = (r"\bxargs\b(?:\s+(?:-[0-9A-Za-z]*[nPLIdEsaJRS]\s*(?:\x27[^\x27]*\x27|\"[^\"]*\"|[^\s\x27\"]\S*)"
             r"|--[\w-]+(?:=\S*)?|-\S+))*\s+"
             # wrappers it may run first: xargs sudo unlink, xargs -0 nice unlink, xargs env X=1 unlink
             r"(?:(?:\S*/)?(?:sudo|doas|nice|ionice|env|command|time|nohup|timeout|stdbuf|caffeinate|arch|xcrun)\s+"
             r"(?:-\S+\s+|\w+=\S*\s+|\d+[smhd]?\s+)*)*")


def shell_text_reasons(t):
    if re.search(r"\bg?find\b(?:\\;|[^;|&\n])*\s-delete\b", t):
        return "find -delete"
    m = re.search(CMDPOS + r"(unlink|shred|srm)\s+\S", t)
    if m:
        return m.group(1)
    m = re.search(XARGS_CMD + r"[\\\x27\"]*(?:\S*/)?(unlink|shred|srm)[\x27\"]*(?![\w.-])", t)
    if m:
        return "xargs " + m.group(1) + " (its operands arrive on stdin)"
    m = re.search(r"\bparallel\b[^;|&\n]*?(?<![\w./-])(?:\S*/)?(unlink|shred|srm)(?![\w.-])", t)
    if m:
        return "parallel " + m.group(1) + " (its operands arrive on stdin)"
    m = re.search(r"\bfd(?:find)?\b[^;|&\n]*\s(?:-[A-Za-z]*[xX]|--exec|--exec-batch)\s+[\\\x27\"]*(?:\S*/)?(rm|unlink|shred|srm)[\x27\"]*(?![\w.-])", t)
    if m:
        return "fd -x " + m.group(1) + " (fd runs it directly, so it is not rewritten to the Trash)"
    if re.search(CMDPOS + r"\\?rm\s+(?:-\w+\s+)*-[A-Za-z]*P", t):
        return "rm -P (overwrite)"
    if re.search(CMDPOS + r"(?:(?:npx|bunx|yarn|pnpm\s+(?:dlx|exec)|npm\s+exec)\s+(?:-\S+\s+)*)?rimraf\b", t):
        return "rimraf"
    for m in re.finditer(r"\bgit\s+(?:-\S+\s+(?:\S+\s+)?)*rm\b([^;&|\n]*)", t):
        a = m.group(1).split()
        if "--cached" not in a and any(x == "--force" or re.match(r"^-[A-Za-z]*f", x) for x in a if x.startswith("-")):
            return "git rm -f (drops uncommitted changes; plain git rm or git rm --cached is fine)"
    for m in re.finditer(r"\bgit\s+(?:-[Cc]\s+\S+\s+|--?\S+\s+)*clean\b([^;&|\n]*)", t):
        if git_clean_forced(m.group(1)):
            return "git clean (anything but a dry run -n deletes)"
    return None


def interp_runs_deleter(raw):
    """An interpreter's subprocess strings that run a protected deleter."""
    norm = re.sub(r"[\x27\"\[\],()]", " ", raw)
    if re.search(r"\bg?find\b", norm) and re.search(r"(?<![\w-])-delete\b", norm):
        return "find -delete"
    m = re.search(r"\b(unlink|shred|srm)\s+[-\w./~$]", norm)
    if m:
        return m.group(1)
    # Argument lists as string literals, one element each (a value may hold spaces, the list
    # may span lines, Black-style): ["git", "-C", "my dir", "worktree", "remove", "--force", "x"]
    nocom = re.sub(r"(\"(?:[^\"\\\n]|\\.)*\"|\x27(?:[^\x27\\\n]|\\.)*\x27)|#[^\n]*", lambda m: m.group(1) or "", raw)   # a # comment line between list elements
    for m in re.finditer(r"(?:(?:\"[^\"\n]*\"|\x27[^\x27\n]*\x27)\s*,\s*)+(?:\"[^\"\n]*\"|\x27[^\x27\n]*\x27)", nocom.replace("\\\"", "\"").replace("\\\x27", "\x27")):
        lits = [a if a else b for a, b in re.findall(r"\"([^\"\n]*)\"|\x27([^\x27\n]*)\x27", m.group(0))]
        for k, x in enumerate(lits):
            if os.path.basename(x) == "git":
                r = git_reason(lits[k + 1:])
                if r: return r
    toks = re.sub(r"[;|&<>`()]+", " ; ", norm.replace("\n", " ; ")).split()
    for k, t in enumerate(toks):                 # every git, not the first: a plain removal hides nothing
        if os.path.basename(t) == "git":
            args = []
            for y in toks[k + 1:]:
                if y == ";": break
                args.append(y)
            r = git_reason(args)
            if r: return r
    return None


def reasons(raw, depth=0):
    if depth > 3:
        return None
    lines, exe, prose_subs = split_heredocs(raw)
    # Comments are already gone (a comment ending in \ does not continue), so joining line
    # continuations now cannot pull the next line into a comment.
    split = lines
    raw, lines, exe = (x.replace("\\\n", "") for x in (raw, lines, exe))
    if len(re.findall(RM_WORD, lines)) > len(re.findall(RM_WORD, split)):
        return "rm split by a line continuation, which is not rewritten to the Trash"
    outer = unquoted(lines)
    shell = bool(SHELLISH.search(outer) or SHELLISH.search(exe) or re.search(r"\|\s*(?:sudo\s+)?(?:\S*/)?(?:sh|bash|zsh|dash|ksh)\b", outer))
    interp = INTERP.search(outer) or INTERP.search(exe) or (shell and INTERP.search(lines))
    if interp:
        who = interp.group(0).strip(" \t;&|(`\n{!\x27\"")
        m = DEL_API.search(raw)
        if m:
            return who + " in a command whose text calls a deletion (" + " ".join(m.group(0).split())[:60] + ")"
        for a in re.finditer(r"\bimport\s+(?:os|shutil)\s+as\s+(\w+)", raw):
            if re.search(r"\b" + re.escape(a.group(1)) + r"\.(remove|unlink|rmdir|removedirs|rmtree)\b", raw):
                return "an interpreter that deletes files directly (" + a.group(1) + ".remove)"
        r = interp_runs_deleter(raw)
        if r:
            return "an interpreter that runs " + r
    if shell:
        # rm the shell runs from text rm-to-trash.sh cannot rewrite: quoted text, an executed
        # heredoc, an eval/trap argument, or text piped into a shell.
        if len(re.findall(RM_WORD, lines)) + len(re.findall(RM_WORD, exe)) > len(re.findall(RM_WORD, outer)):
            sm = SHELLISH.search(outer) or SHELLISH.search(exe)
            who = sm.group(0).strip(" \t;&|(`\n{!") if sm else "a shell"
            return "rm inside quoted text or a heredoc, with " + who + " in the command to run it, where it is not rewritten to the Trash"
        if re.search(r"\b(?:eval|trap)\s+(?:\S+\s+)*?" + RM_WORD, outer):
            return "rm run through eval or trap, where it is not rewritten to the Trash"
        if re.search(RM_WORD + r"[^|\n]*\|\s*(?:sudo\s+)?(?:\S*/)?(?:sh|bash|zsh|dash|ksh)\b", outer):
            return "rm text piped into a shell, where it is not rewritten to the Trash"
    # rm spelled so that rm-to-trash.sh does not recognise it: quoted, escaped, held in a
    # variable or looked up. Checked on the text with its quotes, since the quotes are the trick.
    qrm = quoted_mask(lines)
    if any(not qrm[m.start()] for m in re.finditer(
                 r"(?:^|[;&|(`\n{!]|\$\(|\s-(?:exec|execdir|ok|okdir)(?=\s))\s*(?:\w+=\S*\s+)*"
                 r"(?:(?:command(?!\s+-[vV])|builtin|exec|sudo|doas|nice|env|nohup|time)\s+(?:-\S+\s+)*)*"
                 r"(?!\\rm\s)(?=\S*[\\\x27\"])[\\\x27\"]*(?:[\w.-]*/)*[\\\x27\"]*r[\\\x27\"]*m[\x27\"]*(?:\s|$)", lines)) \
            or re.search(XARGS_CMD + r"(?=\S*[\\\x27\"])[\\\x27\"]*(?:\S*/)?r[\\\x27\"]*m[\x27\"]*(?:\s|$)", lines):
        return "a quoted or escaped rm, which is not rewritten to the Trash"
    inq, insq = quoted_mask(lines), quoted_mask(lines, single_only=True)
    # $(which rm) runs wherever $( ) runs: outside single quotes and not escaped as \$(
    for m in re.finditer(r"(?<!\\)(?:\$\(|`)\s*(?:which|command\s+-[vV]|type\s+-[pP])\s+rm\s*[)`]", lines):
        if not insq[m.start()]:
            return "rm through a lookup ($(which rm)), which is not rewritten to the Trash"
    for m in re.finditer(r"(?:^|[;&|\s])(\w+=)[\x27\"]?(?:\S*/)?rm(?:[\x27\"\s;)]|$)", lines):
        if not inq[m.start(1)]:
            return "rm through a variable, which is not rewritten to the Trash"
    m = re.search(XARGS_CMD + r"[\\\x27\"]+(?:\S*/)?(unlink|shred|srm)[\x27\"]*(?![\w.-])", lines)
    if m:                              # a quoted deleter as the command xargs runs
        return "xargs " + m.group(1) + " (its operands arrive on stdin)"
    for t in (lines, exe):
        r = walk_reason(t, bool(shell))
        if r:
            return r
    for t in [outer, exe] + ([lines] if shell else []):
        r = shell_text_reasons(t)
        if r:
            return r
    for sub in substitutions(lines) + prose_subs:
        r = reasons(sub, depth + 1)
        if r:
            return r
    return None


# --- Deletes on a remote host -------------------------------------------------------------
SSH_VAL = set("-B -b -c -D -E -e -F -I -i -J -L -l -m -O -o -P -p -Q -R -S -W -w".split())
SFTP_VAL = set("-B -b -c -D -F -i -J -l -o -P -R -S -s -X".split())
RSYNC_VAL = {"-e", "--rsh", "--exclude", "--include", "-f", "--filter", "--files-from", "--exclude-from", "--include-from",
             "--backup-dir", "--suffix", "-T", "--temp-dir", "--log-file", "--partial-dir", "--compare-dest", "--copy-dest",
             "--link-dest", "--bwlimit", "--port", "--password-file", "--rsync-path", "--chown", "--chmod", "-M",
             "--remote-option", "--max-size", "--min-size", "--timeout", "--out-format", "--info", "--debug", "--max-delete",
             "-B", "--block-size", "--contimeout", "--address", "--sockopts", "--iconv", "--checksum-seed",
             "--modify-window", "--max-alloc", "--stop-after", "--stop-at", "--usermap", "--groupmap",
             "--skip-compress", "--compress-level", "--outbuf", "--write-batch", "--read-batch",
             "--only-write-batch", "--early-input", "--protocol", "--checksum-choice", "--compress-choice",
             "--log-file-format", "--max-delete", "--delay-updates-dir", "--files-from", "--from0-file", "--copy-as"}
DEL_VERBS = {"rm", "rmdir", "unlink", "shred", "srm", "rimraf"}
RSYNC_DELETE_OPTION = re.compile(r"^--del(ete(-(before|during|delay|after|excluded|missing-args))?)?$")
RSYNC_SOURCE_OPTIONS = {"--remove-source-files", "--remove-sent-files"}
ZIP_MOVE_OPTION = re.compile(r"^-[A-Za-z0-9]*m[A-Za-z0-9]*$")
FIND_DELETE_OPTION = "-delete"
TAR_REMOVE_OPTION = "--remove-files"
HD_RE = r"(?<!<)<<(?!<)-?\s*(\\?[\x27\"]?)([^\s;|&<>()\x27\"]+)[\x27\"]?"
REMOTE_FILE, MOVED = False, None      # read_local: a path on the other host; a relative path after a cd
ESC = {";": "\x02", "(": "\x05", ")": "\x06"}      # escaped \; \( \): words of find, not shell operators
# Command position in plain text, for the backstop: after a separator, a wrapper with its options, or find -exec.
POS = (r"(?:^|[;&|(`\n{]|\$\(|\b(?:then|do|else|xargs|exec|env|sudo|doas|nohup|time|command|nice|ionice|timeout|busybox|parallel|taskset|chrt|setsid|stdbuf|unbuffer)"
       r"\s+(?:-\S+\s+(?:[^-\s]\S*\s+)?)*|\s-(?:exec|execdir|ok|okdir)\s+)[ \t]*(?:\w+=\S*\s+)*(?:\S*/)?")


PROJECT_RUNNERS = {"pytest", "py.test", "tox", "nox", "go", "cargo", "make", "rspec", "jest",
                   "phpunit", "mvn", "gradle", "ctest", "rails", "rake", "mix", "dotnet"}
# Commands whose arguments are words and patterns, not commands to run: a deleting word after them is data.
NOISE = {"grep", "egrep", "fgrep", "zgrep", "bzgrep", "xzgrep", "zegrep", "fd", "rg", "ag", "ack",
         "echo", "printf", "man", "which", "type", "whereis", "apropos", "docker", "docker-compose",
         "podman", "podman-compose", "nerdctl", "git", "npm", "yarn", "pnpm", "kubectl", "helm", "apt", "apt-get", "yum", "dnf", "brew",
         "pip", "pip3", "cat", "less", "more", "tail", "head", "sed", "awk", "ls", "test", "[", "[[", "find", "gfind",
         "history", "alias", "complete", "logger", "wall", "write", "tee", "cut", "tr", "sort", "wc", "journalctl",
         "jq", "yq", "xmllint", "xmlstarlet", "csvgrep", "csvcut", "sqlite3", "psql", "mysql", "mariadb",
         "column", "uniq", "bat", "nl", "diff", "cmp", "comm", "od", "hexdump", "strings", "file", "stat",
         "du", "df", "lsof", "ps", "pgrep", "dmesg"} | PROJECT_RUNNERS


def remote_data_command(b, args):
    # SQLite can escape to the shell. Do not exempt that mode just because SQL is data.
    if b == "sqlite3" and re.search(r"\.shell\b|\bsystem\b", " ".join(args), re.I): return False
    if b == "systemctl":
        i = 0
        while i < len(args) and args[i].startswith("-"):
            i += remote_opt_width(args[i], {"-H", "--host", "-M", "--machine", "-t", "--type", "--state", "-p", "--property", "-n", "--lines"})
        return i < len(args) and args[i] == "status"
    return b in NOISE


def coarse(text):
    """The backstop under the parser: a deleting command in a text that runs remotely, found by
    pattern where the parser found nothing. It reads executable text only: comments are out, and so
    are heredoc bodies (one that a shell runs has been read by the parser; one that is written to a
    file is data). A deleting word after a command that takes words as data (NOISE) is data, also
    behind sudo, env, xargs and the other wrappers."""
    code = heredocs(text)[0]
    r = None
    for w, _, _ in (segs(code) or []):
        i = remote_command_start(w)
        if i is None: continue
        b = os.path.basename(w[i])
        if remote_data_command(b, w[i + 1:]): continue
        if b == "sqlite3" and re.search(r"\b(?:" + "|".join(DEL_VERBS) + r")\b", " ".join(w[i + 1:])):
            r = "sqlite3 shell/system escape"; break
        # These commands have explicit source/payload boundaries in script_dels. Re-scanning
        # their argv here would turn filters, script arguments and nested searches into code.
        if INTERP.fullmatch(b) or b in SHELL_NAMES | {"su", "runuser", "flock", "eval", "trap", "ssh", "autossh"}: continue
        # Resolve wrappers before searching command positions: their option operands and the
        # arguments of grep/git/etc. must never become executable words in the backstop.
        bare = unquoted(join(w[i:]))
        m = re.search(POS + r"\\?(rm|rmdir|unlink|shred|srm)(?=\s|$)", bare)
        if m: r = m.group(1); break
        if re.search(r"\bg?find\b(?:\\;|[^;|&\n])*\s-delete\b", bare):
            r = "find -delete"; break
        # behind a wrapper nobody listed (chroot DIR rm -rf x, setpriv ... -- rm x): the word, then
        # options and a path-like operand, in a command that is not known to take such words as data
        for n in range(i + 1, len(w) - 1):
            if w[n] in ("rm", "rmdir", "unlink", "shred", "srm"):
                ops = [a for a in w[n + 1:] if a != "--" and not a.startswith("-")]
                flagged = any(a.startswith("-") and a != "--" for a in w[n + 1:])
                if ops and (flagged or "/" in ops[0] or ops[0][:1] in "~$."): r = w[n]; break
        if r: break
    return ("a deleting command (" + r + ") that the parser could not place; read the text") if r else None


def heredocs(text):
    """(the command lines without comments and heredoc bodies, {marker: [body, ...]} in order of appearance)."""
    out, bodies, pending, q = [], {}, [], (None, [])
    rows = text.split("\n")
    for n, line in enumerate(rows):
        if pending:
            if line.strip() == pending[0]: pending.pop(0)
            else: bodies[pending[0]][-1].append(line)
            continue
        line, q, outside = scan_line(line, q)
        out.append(line)
        for m in re.finditer(HD_RE, line):
            if outside[m.start()] and any(r.strip() == m.group(2) for r in rows[n + 1:]):
                pending.append(m.group(2)); bodies.setdefault(m.group(2), []).append([])
    return "\n".join(out), {k: ["\n".join(b) for b in v] for k, v in bodies.items()}


def mask_subs(t):
    """$( ) and backtick spans outside single quotes replaced by placeholders, so that the
    parentheses inside them do not split the word they belong to: (text, the spans)."""
    nosq = re.sub(r"\x27[^\x27]*\x27", lambda m: "\x27" + " " * (len(m.group(0)) - 2) + "\x27", t)
    out, subs, i, last = [], [], 0, 0
    while True:
        m = re.search(r"(?<!\\)(?:\$\(|`)", nosq[i:])
        if not m: break
        s = i + m.start()
        if nosq[s] == "`":
            e = nosq.find("`", s + 1); e = len(nosq) if e < 0 else e + 1
        else:
            d, e = 1, s + 2
            while e < len(nosq) and d: d += {"(": 1, ")": -1}.get(nosq[e], 0); e += 1
        out.append(t[last:s]); out.append("\x03%d\x03" % len(subs)); subs.append(t[s:e]); last = i = e
    out.append(t[last:])
    return "".join(out), subs


def piped(pre):
    """Whether the operators before a command make it read the previous command's output. A newline
    after the | (a pipeline continued on the next line) arrives as | followed by ;."""
    return bool(re.search(r"(?<!\|)\|&?(?!\|)", pre))          # | or |&, also inside a run like )| ; never ||


def live_subs(code):
    """substitutions() without the escaped \\$( forms, which are literal text in a message."""
    return substitutions(re.sub(r"\\\$\(", "\\$ (", code))


def opt_width(a, vals):
    """How many words an ssh option word takes: -p 2222 is two, -p2222 and -tt one, -tp 2222 two
    (the first letter in the cluster that takes a value takes the rest of the word, or the next word)."""
    for n, ch in enumerate(a[1:]):
        if "-" + ch in vals: return 2 if n == len(a) - 2 else 1
    return 1


def ssh_target(args, vals):
    """Keep explicit connection settings while resolving the host and payload. Never read
    SSH config or execute ProxyCommand; the same parser also handles SSH inside a payload."""
    j, hostname, options = 0, None, []

    def scan_options():
        nonlocal j, hostname
        while j < len(args) and args[j].startswith("-") and args[j] != "--":
            a, width = args[j], opt_width(args[j], vals)
            for n, ch in enumerate(a[1:]):
                flag = "-" + ch
                if flag not in vals: continue
                value = a[n + 2:] or (args[j + 1] if j + 1 < len(args) else "")
                key, setting = "", ""
                if flag == "-o":
                    m = re.match(r"^\s*([^\s=]+)(?:\s*=\s*|\s+)(.*)$", value)
                    if m: key, setting = m.group(1).lower(), m.group(2).strip()
                if key == "hostname" and hostname is None: hostname = setting
                if flag in {"-J", "-p", "-W", "-F", "-l"} or key in {"hostname", "proxyjump", "proxycommand", "port", "user"}:
                    note = join(args[j:j + width])
                    if flag == "-F": note += " (config file in use; real destination may come from that file)"
                    options.append(note)
                break       # the rest of this option word is its value, not more flags
            j += width

    scan_options()
    if j < len(args) and args[j] == "--": j += 1
    if j >= len(args): return None, [], options
    host, j = args[j], j + 1
    scan_options()           # ssh host -p 2222 cmd
    if j < len(args) and args[j] == "--": j += 1
    if hostname is not None: host = hostname + " (ssh alias " + host + ")"
    return host, args[j:], options


def remote_opt_width(a, vals):
    """Separate long-option values, or the first value-taking short option in a cluster."""
    if a in vals: return 2
    return 1 if a.startswith("--") else opt_width(a, vals)


REMOTE_WRAPPER_VAL = {
    "sudo": SUDO_VAL | {"--close-from", "--command-timeout", "--other-user", "--role", "--type"},
    "doas": {"-u", "-C"}, "nice": {"-n", "--adjustment"},
    "env": {"-u", "-C", "-S", "-P", "--unset", "--chdir", "--split-string"},
    "xargs": XARGS_VAL | {"--max-args", "--replace", "--delimiter", "--eof", "--max-lines",
                           "--max-procs", "--max-chars", "--arg-file"},
    "command": set(), "builtin": set(), "exec": {"-a"}, "nohup": set(),
    "time": {"-o", "-f", "--output", "--format"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "gtimeout": {"-s", "-k", "--signal", "--kill-after"},
    "ionice": {"-c", "-n", "-p", "-P", "-u", "--class", "--classdata", "--pid", "--pgid", "--uid"},
    "taskset": set(), "chrt": {"-T", "-P", "-D", "--sched-runtime", "--sched-period", "--sched-deadline"},
    "setsid": set(), "chronic": set(), "unbuffer": set(), "caffeinate": {"-t", "-w"},
    "flock": {"-w", "-E", "--wait", "--timeout", "--conflict-exit-code"},
    "stdbuf": {"-i", "-o", "-e", "--input", "--output", "--error"},
    "xcrun": {"-sdk", "--sdk", "-toolchain", "--toolchain"}, "arch": {"-e"},
    "busybox": set(), "parallel": XARGS_VAL | {"-j", "--jobs"},
    "numactl": {"-m", "-p", "-i", "-N", "-C", "--membind", "--preferred", "--interleave",
                "--cpunodebind", "--physcpubind"},
    "watch": {"-n", "--interval"}, "strace": {"-e", "-o", "-p", "-s", "-u"},
    "ltrace": {"-e", "-o", "-p", "-s", "-u"},
    "runuser": {"-u", "-g", "-G", "-s", "-w", "--user", "--group", "--supp-group", "--shell", "--whitelist-environment"},
    "chroot": {"--userspec", "--groups"},
    "setpriv": {"--ruid", "--euid", "--reuid", "--rgid", "--egid", "--regid", "--groups",
                "--inh-caps", "--ambient-caps", "--bounding-set", "--securebits", "--pdeathsig",
                "--selinux-label", "--apparmor-profile", "--landlock-access", "--landlock-rule", "--seccomp-filter"},
    "chpst": {"-u", "-U", "-b", "-e", "-/", "-C", "-n", "-l", "-L", "-m", "-d", "-o", "-p", "-f", "-c", "-t"},
    "uv": {"--directory", "--project", "--config-file", "--cache-dir", "--python", "-p",
           "--with", "--with-editable", "--with-requirements", "--extra", "--group", "--package", "--env-file", "--index", "--index-url"},
    "poetry": {"-C", "--directory", "-P", "--project"},
    "pipenv": {"--python"},
    "pipx": {"--spec", "--python", "--pip-args", "--index-url"},
    "hatch": {"-e", "--env", "-p", "--project"},
    "pdm": {"-p", "--project", "-c", "--config", "-G", "--group"},
    "rye": {"--pyproject"},
    "conda": {"-n", "--name", "-p", "--prefix", "--cwd"},
    "tox": {"-e", "-c", "--conf", "--workdir", "--root"},
    "npx": {"-p", "--package", "--cache", "--registry", "--userconfig"},
    "bunx": {"-p", "--package"}, "pnpx": {"--package"},
    "pnpm": {"-C", "--dir", "--filter", "--package", "--store-dir"},
    "yarn": {"--cwd", "--cache-folder", "--modules-folder", "-p", "--package"},
    "npm": {"--prefix", "--workspace", "-w", "--package", "--cache", "--registry"},
    "corepack": set(), "bundle": {"--gemfile", "--path"},
}
REMOTE_WRAPPER_VAL["uvx"] = REMOTE_WRAPPER_VAL["uv"] | {"--from"}
# Only these subcommands launch another tool. In particular, package-manager rm/remove
# stays attached to npm/pnpm/yarn, whose operands are packages rather than filesystem paths.
# Their run subcommand names project scripts (even a script named unlink), not OS commands.
REMOTE_LAUNCH_SUBCOMMANDS = {
    "uv": {"run"}, "poetry": {"run"}, "pipenv": {"run"}, "pipx": {"run"},
    "hatch": {"run"}, "pdm": {"run"}, "rye": {"run"}, "conda": {"run"},
    "pnpm": {"exec", "dlx"}, "yarn": {"exec", "dlx"}, "npm": {"exec"},
    "bundle": {"exec"},
}


# rm, rmdir and their kin; sftp, ftp and lftp (mirror deletes with an option); docker; git; RouterOS; other tools
SPELLS = re.compile(r"(?i)(?<![a-z0-9])(?:g?rm|rmtrash|g?rmdir|rmi|rmd|xrmd|rd|mrm|mrmdir|srm|del|dele|mdel|mdele|rem|mirror|uninstall|teardown|flush|reset|prune|autoprune|autoremove|flushall|flushdb|vacuum|drop|dropdb|dropuser|userdel|mkfs|wipefs|trash|discard|erase|purge|wipe|truncate|destroy|expunge)(?![a-z0-9])"
                    r"|(?<![a-z0-9-])format(?![a-z0-9])|(?<![0-9a-f])(?:0x)?72\s+(?:0x)?6d|(?<![a-z0-9])(?:dist|auto)?clean|unlink|shred|rimraf|rmtree|rmsync|rmdirsync|emptydir|delet|remov|reset-configuration|--del|--move")
# `/exit` typed into a pane is a command of the program there, `/ip address print` one of a router's menu: a word right
# under / without an extension is no script when the text it stands in is literal, spells no delete and loads no file
# (`/import file-name=x.rsc` runs one).
LOADS = re.compile(r"(?i)[$`]|(?<![a-z0-9])(?:import|run|execute|source|load|fetch|restore|call)(?![a-z0-9])")
MENU_WORD = re.compile(r"/[A-Za-z][A-Za-z0-9:_-]*")


SYSTEM_COMMAND_DIRS = {"/bin", "/usr/bin", "/usr/sbin", "/sbin", "/usr/local/bin",
                       "/usr/local/sbin", "/opt/homebrew/bin"}


def remote_script_path(word):
    # Only direct children of system directories have bare-command semantics.
    return ("/" in word or word.startswith("~")) and os.path.dirname(word) not in SYSTEM_COMMAND_DIRS


def remote_command_start(w, inspect_paths=False):
    """Shared command resolution for remote parsing and its backstop; LOCAL keeps its resolver."""
    i = 0
    while i < len(w):
        x = w[i]; b = os.path.basename(x)
        if re.match(r"[A-Za-z_]\w*\+?=", x) or x in KEYWORDS: i += 1; continue
        if inspect_paths and remote_script_path(x): return i
        if b not in REMOTE_WRAPPER_VAL: return i
        start = i
        if b == "runuser" and not any(a in ("-u", "--user") or a.startswith(("-u", "--user=")) for a in w[i + 1:]): return i
        vals = REMOTE_WRAPPER_VAL[b]
        i += 1
        terminated = False
        while i < len(w) and w[i].startswith("-"):
            a = w[i]
            if a == "--": i += 1; terminated = True; break
            if b in ("flock", "runuser") and a in ("-c", "--command", "--session-command"): return start
            if b == "command" and re.match(r"^-[A-Za-z]*[vV]", a): return None
            if b == "xcrun" and a in ("--find", "-f", "--show-sdk-path", "--show-sdk-version"): return None
            i += remote_opt_width(a, vals)
        if b == "tox" and not terminated: return start
        if b in REMOTE_LAUNCH_SUBCOMMANDS:
            if i >= len(w) or w[i] not in REMOTE_LAUNCH_SUBCOMMANDS[b]: return start
            i += 1
            while i < len(w) and w[i].startswith("-"):
                if w[i] == "--": i += 1; break
                i += remote_opt_width(w[i], vals)
        if b in ("timeout", "gtimeout", "taskset", "chrt", "flock", "chroot"): i += 1  # duration, CPU mask, priority, lock, root
        if b == "flock" and i < len(w) and w[i] in ("-c", "--command"): return start
    return None


ANSI_ESC = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v",
            "\\": "\\", "\x27": "\x27", "\"": "\"", "?": "?"}


def ansi_c(text):
    """Decode the $'...' words outside other quotes into the single-quoted word bash makes of them,
    so $'\t'word is a tab followed by word, not a backslash. Other text is returned as it is."""
    if "$\x27" not in text: return text
    out, i, n, q = [], 0, len(text), None
    while i < n:
        c = text[i]
        if q == "\x27":
            out.append(c); q = None if c == "\x27" else q; i += 1; continue
        if q == "\"":
            if c == "\\" and i + 1 < n: out.append(text[i:i + 2]); i += 2; continue
            out.append(c); q = None if c == "\"" else q; i += 1; continue
        if c == "\\" and i + 1 < n: out.append(text[i:i + 2]); i += 2; continue
        if c == "$" and text[i + 1:i + 2] == "\x27":
            j, buf = i + 2, []
            while j < n and text[j] != "\x27":
                if text[j] == "\\" and j + 1 < n:
                    e = text[j + 1]
                    m = re.match(r"[0-7]{1,3}", text[j + 1:]) if e in "01234567" else None
                    x = re.match(r"x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}", text[j + 1:])
                    if m: buf.append(chr(int(m.group(0), 8) & 255)); j += 1 + len(m.group(0)); continue
                    if x:
                        try: buf.append(chr(int(x.group(0)[1:], 16)))
                        except ValueError: buf.append("?")
                        j += 1 + len(x.group(0)); continue
                    buf.append(ANSI_ESC.get(e, "\\" + e)); j += 2; continue
                buf.append(text[j]); j += 1
            out.append("\x27" + "".join(buf).replace("\x00", "").replace("\x27", "\x27\\\x27\x27") + "\x27")
            i = j + 1; continue
        if c in "\x27\"": q = c
        out.append(c); i += 1
    return "".join(out)


class ShellWord(str):
    """A decoded word with the variable names its shell would expand."""
    def __new__(cls, text):
        obj = super().__new__(cls, text.replace("\x08", "$"))
        obj.expansions = set(re.findall(r"\x08\{?([A-Za-z_]\w*)", text))
        return obj


def segs(text, bodies=None, track_expansions=False):
    """The simple commands of a shell text, in order: (words, the operator before it, [(redirection, target)]).
    A newline ends a command only outside quotes: inside a quoted word it belongs to the text that
    word carries (a remote script), which is parsed on its own, comments included. An escaped \\; is
    a word (find's terminator), not a separator. Each heredoc redirection gets its own body, in order
    of appearance, as ("<<body", text)."""
    t, subs = mask_subs(ansi_c(text.replace("\\\n", "")))
    if track_expansions:
        # Preserve local-shell expansion before shlex removes the payload's outer quotes.
        single, quoted = quoted_mask(t, single_only=True), quoted_mask(t)
        escaped = set(m.start() + 1 for m in re.finditer(r"\\.", t))
        t = "".join("" if c == "\\" and k + 1 in escaped and t[k + 1:k + 2] == "$" and quoted[k] and not single[k]
                    else "\x08" if c == "$" and not single[k] and k not in escaped else c
                    for k, c in enumerate(t))
    inq = quoted_mask(t)
    # both only outside quotes: inside a quoted word they belong to the text that word carries
    def piece(k, c):
        if c == ";" and inq[k]: return ESC[c]
        if c == "\n" and not inq[k]: return " ; "
        if c in ";()" and k and t[k - 1] == "\\" and not inq[k]: return " " + ESC[c] + " "
        return c
    t = re.sub(r"\\( [\x02\x05\x06] )", r"\1", "".join(piece(k, c) for k, c in enumerate(t)))
    try:
        lx = shlex.shlex(t, posix=True, punctuation_chars=True)
        lx.whitespace_split = True; lx.commenters = ""
        toks = list(lx)
    except ValueError:
        return None
    back = lambda x: re.sub("\x03(\\d+)\x03", lambda m: subs[int(m.group(1))], x).replace("\x02", ";").replace("\x05", "(").replace("\x06", ")")
    out, cur, red, pre, op = [], [], [], "", None
    for tok in toks:
        if op:
            if op in ("<<", "<<-") and bodies is not None:
                marker = tok.replace("\x08", "$") if track_expansions else tok
                b = bodies.get(marker) or bodies.get(marker.lstrip("-")) or [""]      # <<-EOF arrives as << and -EOF
                red.append(("<<body", b.pop(0) if len(b) > 1 else b[0]))
            else:
                value = back(tok).lstrip("\x07")
                red.append((op, ShellWord(value) if track_expansions else value))
            op = None
            if tok.endswith("(") and set(tok) <= PUNCT:       # < <(cmd): unreadable input, and cmd is a command of its own
                out.append((cur, pre, red)); cur, red, pre = [], [], "("
            continue
        if tok and set(tok) <= PUNCT:
            if ("<" in tok or ">" in tok) and not tok.endswith("("):
                if cur and cur[-1].isdigit() and len(cur[-1]) == 1: cur.pop()     # 2>file: a descriptor, not an operand
                op = tok
            else:
                if cur or red:
                    out.append((cur, pre, red)); cur, red, pre = [], [], tok
                else:
                    pre = (pre + " " + tok).strip()
            continue
        word = ShellWord(back(tok)) if track_expansions else back(tok)
        cur.append(word)
    if cur or red: out.append((cur, pre, red))
    return out


def operands(args):
    out, done = [], False
    for a in args:
        if a == "--" and not done: done = True
        elif done or not a.startswith("-"): out.append(a)
    return out


def join(words):
    return " ".join(shlex.quote(x) for x in words)


def shell_input(w):
    """Resolve the shell's input as (kind, source), ignoring its script arguments."""
    i = remote_command_start(w)
    if i is None: return None, None
    if os.path.basename(w[i]) in ("source", "."):
        args = w[i + 1:]
        if args[:1] == ["--"]: args = args[1:]
        return ("file", args[0]) if args else (None, None)
    if os.path.basename(w[i]) not in SHELL_NAMES: return None, None
    args = w[i + 1:]
    j, stdin, command = 0, False, False
    while j < len(args):
        a = args[j]
        if a == "--":
            j += 1
            break
        if a == "-": return "stdin", None
        if not a.startswith(("-", "+")): break
        if a in ("--help", "--version"): return None, None
        if a in ("--rcfile", "--init-file"):
            j += 2
            continue
        if re.fullmatch(r"[-+][A-Za-z]+", a):
            if a.startswith("-") and "n" in a: return None, None
            stdin |= a.startswith("-") and "s" in a
            command |= a.startswith("-") and "c" in a
            if a.endswith(("o", "O")): j += 1
        j += 1
    if command: return ("command", args[j]) if j < len(args) else (None, None)
    if stdin or j == len(args): return "stdin", None
    return "file", args[j]


def shell_reads_stdin(w):
    return shell_input(w)[0] == "stdin"


class Chg(str):
    """The directory a literal cd moved to: paths resolve against it, and messages say it changed."""


def changed(cwd):
    return cwd is MOVED or isinstance(cwd, Chg)


HOME_DIR = os.environ.get("HOME") or os.path.expanduser("~")
PERSONAL = os.path.join(HOME_DIR, ".megavibe", "personal")    # never from the environment: a project's settings can set env


def trusted_hosts():
    """Read the optional user-owned list. Never resolve names or write entries."""
    names, networks = set(), []
    try:
        with open(os.path.join(PERSONAL, "trusted-hosts"), errors="replace") as f:
            for line in f:
                entry = line.split("#", 1)[0].strip()
                if "/" in entry:
                    try: networks.append(ipaddress.IPv4Network(entry))
                    except ValueError: pass
                elif re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?", entry):
                    names.add(entry.lower())
    except OSError:
        pass
    return names, networks


TRUSTED_NAMES, TRUSTED_NETWORKS = trusted_hosts()


def trusted_host(destination):
    # Anchored literal matching rejects substitutions, arrays, globs and lookalikes.
    m = re.fullmatch(r"(?:[A-Za-z0-9_.-]+@)?([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)(?::[0-9]+)?", destination)
    if not m: return False
    host = m.group(1).lower()
    if host in TRUSTED_NAMES: return True
    try: address = ipaddress.IPv4Address(host)
    except ValueError: return False
    return any(address in network for network in TRUSTED_NETWORKS)


def trusted_connection(host, options):
    # Identity and port options do not redirect the connection. Other explicit
    # connection settings stay conservative, including proxy/config overrides.
    if not trusted_host(host): return False
    for opt in options:
        words = shlex.split(opt)
        for n, ch in enumerate(words[0][1:], 1):
            flag = "-" + ch
            if flag not in SSH_VAL: continue
            value = words[0][n + 1:] or (words[1] if len(words) > 1 else "")
            if flag == "-o":
                m = re.fullmatch(r"(?i)(port|user)(?:\s*=\s*|\s+)(\S+)", value)
                if not m: return False
                flag, value = ("-p" if m.group(1).lower() == "port" else "-l"), m.group(2)
            if flag not in {"-p", "-l"} or not re.fullmatch(r"\d+" if flag == "-p" else r"[A-Za-z0-9_.-]+", value): return False
            break
    return True


SAFE_SSH_O = {"port", "user", "identityfile", "batchmode", "connecttimeout", "stricthostkeychecking",
              "serveraliveinterval", "serveralivecountmax", "connectionattempts", "loglevel", "forwardagent",
              "compression", "userknownhostsfile", "globalknownhostsfile", "hostkeyalgorithms", "identitiesonly",
              "preferredauthentications", "tcpkeepalive", "addkeystoagent", "requesttty", "pubkeyauthentication"}


def plain_value(v):
    """No expansion that could smuggle in more option text; a leading HOME or ~ is fine."""
    return not re.search(r"[$`]", re.sub(r"^(\$HOME|\$\{HOME\}|~)(?=/|$)", "", v))


def mosh_plain_options(args):
    """mosh takes unique abbreviations of long options (--ss= for --ssh=), so trust only -p/--port and -4/-6."""
    j = 0
    while j < len(args) and args[j].startswith("-") and args[j] != "--":
        a = args[j]
        if a in ("-p", "--port"):
            if j + 1 >= len(args) or not re.fullmatch(r"\d+(:\d+)?", args[j + 1]): return False
            j += 2
        elif re.fullmatch(r"-p\d+(:\d+)?|--port=\d+(:\d+)?|-4|-6", a): j += 1
        else: return False
    return True


def ssh_plain_options(args, vals):
    """True only when every ssh option is known harmless. ssh_target records just the options that
    visibly redirect the connection; a control socket, Include, Match, LocalCommand or RemoteCommand
    would pass unrecorded, so trust needs this allowlist as well."""
    j = 0

    def scan():
        nonlocal j
        while j < len(args) and args[j].startswith("-") and args[j] != "--":
            a, width = args[j], opt_width(args[j], vals)
            for n, ch in enumerate(a[1:]):
                flag = "-" + ch
                if flag in vals:
                    value = a[n + 2:] or (args[j + 1] if j + 1 < len(args) else "")
                    if flag == "-o":
                        m = re.match(r"^\s*([^\s=]+)(?:\s*=\s*|\s+)(.*)$", value)
                        if not m or m.group(1).lower() not in SAFE_SSH_O or not plain_value(m.group(2)): return False
                    elif flag not in {"-p", "-l", "-i"} or not plain_value(value): return False
                    break
                if ch not in "46qvTtnxACfgkKNXYya": return False
            j += width
        return True

    if not scan(): return False
    if j < len(args) and args[j] == "--": j += 1
    j += 1                   # the host
    return scan()


# Option tables: the short letters, the long options with a value, those without one.
DOCKER_GLOBAL = ({"H": "host", "c": "context", "l": "log-level", "D": "debug", "v": "version", "h": "help"},
                 {"host", "context", "log-level", "config", "tlscacert", "tlscert", "tlskey"},
                 {"debug", "tls", "tlsverify", "version", "help"})
DOCKER_COMPOSE = ({"p": "project-name", "f": "file", "v": "version", "h": "help"},
                  {"project-name", "file", "profile", "env-file", "project-directory", "workdir", "parallel", "progress", "ansi"},
                  {"all-resources", "compatibility", "dry-run", "verbose", "no-ansi", "version", "help"})
DOCKER_MANAGE = ({"D": "debug", "h": "help"}, {"builder"}, {"debug", "help"})
# Commands whose operands are names, never an operation of their own; any other verb may manage objects.
DOCKER_PLAIN = set("""attach build commit cp create diff events exec export history images import info inspect kill load
    login logout logs pause port ps pull push rename restart run save search start stats stop tag top unpause update
    version wait""".split())
DOCKER_REMOVES = {"rm", "rmi", "prune", "remove", "down"}
DOCKER_ENV = re.compile(r"DOCKER_(?:HOST|CONTEXT)")


def docker_flags(args, table):
    """Leading options, read as docker reads them: ([(name, value)] of those with a value, index of the
    first operand, resolved). In a bundle the first flag that takes a value takes the rest of the word
    (less a leading =) or the next word. An unknown option, or an operand held in a variable, ends the
    reading there with resolved False."""
    short, valued, plain = table
    found, j = [], 0
    while j < len(args) and args[j].startswith("-") and args[j] != "-":
        a, name, given, value = args[j], None, "", ""
        if a == "--": j += 1; break
        if a.startswith("--"):
            name, given, value = a[2:].partition("=")
        else:
            for n in range(1, len(a)):
                name = short.get(a[n])
                bound = a[n + 1:n + 2] == "=" and n + 2 < len(a)
                if bound or name not in plain:
                    given = a[n + 1:]
                    value = given[1:] if bound else given
                    break
        if name not in plain:
            if name not in valued: return found, j, False
            if not given:
                j += 1
                value = args[j] if j < len(args) else ""
            found.append((name, value))
        j += 1
    return found, j, not (j < len(args) and re.search(r"[$`]", args[j]))


def docker_options(args):
    """docker's global options: (-H values, number of -H and -c, index of the verb, resolved).
    When they are not resolved every later -H counts too."""
    found, j, resolved = docker_flags(args, DOCKER_GLOBAL)
    hosts = [value for name, value in found if name == "host"]
    if not resolved:
        for n in range(j, len(args)):
            m = re.match(r"(?:--host(?:=|$)|-\w*H=?)(.*)", args[n], re.S)
            if m: hosts.append(m.group(1) or "".join(args[n + 1:n + 2]))
    return hosts, sum(1 for name, _ in found if name in ("host", "context")), j, resolved


def docker_removes(verb, rest):
    """Does this docker command remove containers, images or volumes: by its own verb, or by the operation
    of compose or a management command. Behind an option the guard does not know, or with the operation
    held in a variable, a removing word anywhere after it counts."""
    if verb in ("rm", "rmi", "prune"): return True
    if verb in DOCKER_PLAIN: return False
    _, j, resolved = docker_flags(rest, DOCKER_COMPOSE if verb == "compose" else DOCKER_MANAGE)
    return any(x in DOCKER_REMOVES for x in (rest[j:j + 1] if resolved else rest[j:]))


def docker_line(ss, text):
    """What the whole line says about docker's destination, read once: for every command the last ssh://
    DOCKER_HOST an earlier one assigned or exported, and whether DOCKER_HOST or DOCKER_CONTEXT is named
    anywhere but in front of a docker command. An unset, a local value or the end of a subshell may not
    apply to a later command, so none of them clears the host."""
    named = len(DOCKER_ENV.findall(re.sub(r"[\x22\x27\\\n]", "", ansi_c(text))))
    if not named: return [""] * len(ss), False
    hosts, host = [], ""
    for w, _, _ in ss:
        hosts.append(host)
        i = remote_command_start(w)
        if i is None or w[i] in {"export", "declare", "local", "readonly", "typeset"}:
            host = ([x[12:] for x in w if x.startswith("DOCKER_HOST=ssh://")] or [host])[-1]
        elif os.path.basename(w[i]) == "docker":
            named -= sum(1 for x in w[:i] if x.startswith(("DOCKER_HOST=", "DOCKER_CONTEXT=")))
    return hosts, named != 0


TRUSTED_UNCERTAINTY = {
    "part of the remote command could not be resolved",
    "the filter script could not be resolved",
}


def trusted_findings(rows):
    # Match complete descriptions only: nested-host, input-file, parse-failure
    # and deletion findings must survive, even when they mention uncertainty.
    kept = [row for row in rows if row[1] not in TRUSTED_UNCERTAINTY]
    return kept if any(not row[1].startswith("the whole") and row[1] != "ssh connection options" for row in kept) else []


HOME_OK = [True]      # False once the command assigns HOME or PWD: ~ and $HOME no longer name the hook's own


def expand_word(path, cwd):
    """A literal path word with its leading ~, $HOME, ${HOME}, $PWD, ${PWD} expanded; None when it still
    holds anything the guard cannot know (another variable, a glob, ~user, a substitution) or when the
    command itself changed HOME or PWD."""
    if cwd is REMOTE_FILE: return None
    p = path
    m = re.match(r"^(\$HOME|\$\{HOME\}|~|\$PWD|\$\{PWD\}|~\+)(?=/|$)", p)
    if m:
        tok = m.group(1)
        if tok in ("$PWD", "${PWD}", "~+"):
            if cwd is MOVED or cwd is REMOTE_FILE or not HOME_OK[0]: return None
            base = str(cwd) or os.getcwd()
        else:
            if not HOME_OK[0]: return None
            base = HOME_DIR
        p = base + p[len(tok):]
    elif p.startswith("~"):
        e = os.path.expanduser(p)
        if e == p or not HOME_OK[0]: return None
        p = e
    if re.search(r"[$*?`\[<(]", p): return None
    return p


def resolve_path(path, cwd):
    """The local path a word names, or None when the guard cannot know it."""
    if cwd is REMOTE_FILE: return None
    p = expand_word(path, cwd)
    if p is None: return None
    if not os.path.isabs(p):
        if cwd is MOVED: return None
        p = os.path.join(cwd or ".", p)
    return p


def read_local(path, cwd):
    """A local file's text, or None when the guard cannot know it (a variable, a glob, missing, not a
    regular file, too big, a relative path after a cd it could not follow, a path on the other host)."""
    if cwd is REMOTE_FILE: return None
    if path == "/dev/null": return ""
    p = resolve_path(path, cwd)
    if p is None: return None
    try:
        if not os.path.isfile(p) or os.path.getsize(p) > 1 << 20: return None
        with open(p, errors="replace") as f: return f.read()
    except OSError:
        return None


def stdin_texts(ss, k, cwd, pcwd=Ellipsis):
    """What seg k reads on stdin: [(label, text or None when unreadable)]. pcwd: the directory of the
    command before the pipe, when it differs (a cd inside a subshell)."""
    out = []
    if pcwd is Ellipsis: pcwd = cwd
    w, pre, red = ss[k]
    def from_redirs(red):
        for op, tgt in red:
            if op == "<<body": out.append(("a heredoc", tgt))
            elif op == "<<<": out.append(("a here-string", tgt))
            elif op == "<": out.append(("the file " + tgt, read_local(tgt, cwd)))
    from_redirs(red)
    if piped(pre) and k > 0:
        pw, _, pred = ss[k - 1]
        i = remote_command_start(pw)
        b = os.path.basename(pw[i]) if i is not None else ""
        a = pw[i + 1:] if i is not None else []
        if b == "cat":
            files = operands(a)
            for f in files: out.append(("the file " + f, read_local(f, pcwd)))
            if not files: from_redirs(pred)
        elif b == "echo":
            while a and re.match(r"^-[neE]+$", a[0]): a = a[1:]
            out.append(("the output of: " + join(pw[i:]), " ".join(a).replace("\\n", "\n")))
        elif b == "printf":
            # the format with its arguments filled in when it only uses %s; otherwise every argument
            # as a line of its own (the label carries the command as written either way)
            fmt, rest = (a[0], a[1:]) if a else ("", [])
            n = fmt.count("%s")
            if n and rest and "%" not in fmt.replace("%s", ""):
                parts, text = fmt.split("%s"), ""
                for j in range(0, len(rest), n):         # printf reuses the format until the arguments run out
                    text += "".join(p + c for p, c in zip(parts, (rest[j:j + n] + [""] * n)[:n] + [""]))
            else:
                text = "\n".join(a)
            out.append(("the output of: " + join(pw[i:]), text.replace("\\n", "\n")))
        else: out.append(("the output of " + (b or "a command"), None))
    return out


def rsync_dels(args):
    """(deletes on the destination side, deletes on the source side, positionals); nothing on a dry run."""
    pos, opts, j = [], [], 0
    while j < len(args):
        if args[j] == "--": pos.extend(args[j + 1:]); break
        if args[j].startswith("-"):
            a = args[j]
            # Attached option values are data, including an 'n' in -ffilter or -essh.
            flag = a
            if not a.startswith("--"):
                for n, ch in enumerate(a[1:], 1):
                    if "-" + ch in RSYNC_VAL: flag = a[:n]; break
            opts.append(flag)
            j += remote_opt_width(a, RSYNC_VAL)
        else: pos.append(args[j]); j += 1
    if any(a in ("--dry-run", "--list-only") or re.match(r"^-[A-Za-z]*n[A-Za-z]*$", a) for a in opts): return False, False, []
    args = opts
    dest = any(RSYNC_DELETE_OPTION.match(a) for a in args)
    src = bool(RSYNC_SOURCE_OPTIONS.intersection(args))
    return dest, src, pos


def remote_git(args):
    """Why a git command on the remote side deletes files, or None."""
    i = 0
    while i < len(args):
        if args[i] in GIT_VAL: i += 2; continue
        if args[i].startswith("-"): i += 1; continue
        break
    if args[i:i + 1] == ["rm"] and any(a == "--dry-run" or re.match(r"^-[A-Za-z]*n[A-Za-z]*$", a) for a in args[i + 1:]): return None
    r = git_reason(args)
    if r: return r.split(" (")[0]
    if args[i:i + 2] == ["worktree", "remove"]: return "git worktree remove (it deletes the worktree's untracked and ignored files)"
    return None


def python_source(args, files=None):
    """Executable -c text, None for stdin, or empty text for module/script arguments."""
    j = 0
    while j < len(args):
        a = args[j]
        if a == "--":
            if files is not None and j + 1 < len(args) and args[j + 1] != "-": files.append(args[j + 1])
            return None if j + 1 == len(args) or args[j + 1] == "-" else ""
        if a == "-": return None
        if not a.startswith("-"):
            if files is not None: files.append(a)
            return ""
        if a in ("-h", "-V") or a.startswith(("--help", "--version")): return ""
        if a == "--check-hash-based-pycs": j += 2; continue
        if not a.startswith("--"):
            for n, ch in enumerate(a[1:], 1):
                if ch in "cmWX":
                    value = a[n + 1:] or (args[j + 1] if j + 1 < len(args) else "")
                    if ch == "c": return value
                    if ch == "m": return ""
                    if not a[n + 1:]: j += 1
                    break
        j += 1
    return None


# Only options that take executable source belong here. In particular node -r, ruby -E,
# perl -p and Python -m take modules/encodings or change execution mode, not inline code.
INLINE_CODE = {
    "node": {"-e", "-p", "--eval", "--print"}, "nodejs": {"-e", "-p", "--eval", "--print"},
    "bun": {"-e", "-p", "--eval", "--print"}, "deno": set(),
    "ruby": {"-e"}, "perl": {"-e", "-E"}, "php": {"-r", "-B", "-R", "-E"},
    "lua": {"-e"}, "osascript": {"-e"},
}
INTERP_VALUES = {
    "node": {"-r", "--require", "--import", "--loader", "--experimental-loader", "--test-name-pattern", "--test-skip-pattern", "--test-reporter", "--test-reporter-destination", "--input-type", "--conditions", "-C"},
    "bun": {"-r", "--require", "--preload", "--loader", "--define", "--cwd", "--env-file", "--config", "-c"},
    "deno": {"--config", "-c", "--import-map", "--lock", "--seed", "--v8-flags", "--ext"},
    "ruby": {"-I", "-r", "-E", "--encoding", "-C", "-F", "-K"},
    "perl": {"-I", "-M", "-m", "-F"}, "php": {"-c", "-d", "-z", "--php-ini", "--define"},
    "lua": {"-l"}, "osascript": {"-l", "-s"},
}


def interpreter_source(b, args, files=None):
    """Inline source, None for a stdin script, or empty text for script/subcommand argv.
    Stop at the source boundary; a script's options and arguments are never interpreter code.
    Used for both remote stdin routing and the parser (which owns these commands in coarse).
    """
    if re.fullmatch(r"(?:python|pypy)[0-9.]*", b): return python_source(args, files)
    if b not in INLINE_CODE: return ""
    opts = INLINE_CODE[b]
    vals = INTERP_VALUES.get("node" if b == "nodejs" else b, set())
    sources, j, mode = [], 0, None
    while j < len(args):
        a = args[j]
        if a == "--":
            if files is not None and not sources and j + 1 < len(args) and args[j + 1] != "-": files.append(args[j + 1])
            return "\n".join(sources) if sources else (None if j + 1 == len(args) or args[j + 1] == "-" else "")
        if a == "-": return "\n".join(sources) if sources else None
        if not a.startswith("-"):
            if b in ("deno", "bun") and mode is None and a in ("eval", "run"):
                mode = a; j += 1; continue
            if b == "deno" and mode == "eval": return a
            if files is not None and not sources: files.append(a)
            return "\n".join(sources)
        if a in ("-h", "--help", "-v", "--version") or (b in ("node", "nodejs") and a in ("--test", "-c", "--check")):
            return ""
        if b == "php" and (a in ("-f", "--file", "-F") or a.startswith(("--file=", "-f", "-F"))):
            if files is not None: files.append(a.split("=", 1)[1] if "=" in a else a[2:] or (args[j + 1] if j + 1 < len(args) else "?"))
            return "\n".join(sources)
        if a.startswith("--"):
            flag, eq, value = a.partition("=")
            if flag in opts:
                sources.append(value if eq else (args[j + 1] if j + 1 < len(args) else ""))
                j += 1 if eq else 2
                if b in ("node", "nodejs", "bun"): return "\n".join(sources)
                continue
            j += 2 if flag in vals and not eq else 1
            continue
        # Short options can be clustered and their value can be attached (-weCODE, -Itest).
        for n, ch in enumerate(a[1:], 1):
            flag = "-" + ch
            if flag in opts | vals:
                value = a[n + 1:] or (args[j + 1] if j + 1 < len(args) else "")
                if flag in opts: sources.append(value)
                if not a[n + 1:]: j += 1
                if flag in opts and b in ("node", "nodejs", "bun"): return "\n".join(sources)
                break
        j += 1
    if sources: return "\n".join(sources)
    return "" if b == "deno" else None


def interp_code_dels(b, code_text):
    m = DEL_API.search(code_text)
    r = (b + " code that deletes (" + " ".join(m.group(0).split())[:40] + "); the code") if m else interp_runs_deleter(code_text)
    return [(r, [code_text])] if r else []


def filter_sources(b, args):
    """awk/sed programs only: -e/--expression/--source or the first non-option.
    File names, -v assignments, field separators and input files are data.
    """
    sources, supplied, j = [], False, 0
    vals = {"-v", "--assign", "-F", "--field-separator", "-i", "--include", "-l", "--load"} if b != "sed" else set()
    while j < len(args):
        a = args[j]
        flag, eq, value = a.partition("=")
        if flag in ("-e", "--expression", "--source", "-f", "--file") or a[:2] in ("-e", "-f"):
            short = a[:2] in ("-e", "-f")
            value = a[2:] if short else (value if eq else "")
            if not value:
                j += 1; value = args[j] if j < len(args) else ""
            if flag not in ("-f", "--file") and not a.startswith("-f"): sources.append(value)
            supplied = True
        elif a == "--":
            if not supplied and j + 1 < len(args): sources.append(args[j + 1])
            break
        elif a.startswith("-"): j += remote_opt_width(a, vals) - 1
        elif not supplied: sources.append(a); supplied = True
        j += 1
    return sources


def awk_dels(source, depth):
    # Mask strings, regex literals and comments before locating execution operators. Their
    # contents cannot introduce system() or a pipe, but a string at an operator is shell text.
    pattern = r'"(?:\\.|[^"\\])*"|/(?:\\.|[^/\\\n])*/|#[^\n]*'
    literals = {}
    def mask(m):
        if m.group().startswith('"'):
            literals[m.start()] = re.sub(r'\\(["\\])', r'\1', m.group()[1:-1])
        return " " * len(m.group())
    code = re.sub(pattern, mask, source)
    found = []
    for m in re.finditer(r"\bsystem\s*\(|(?<!\|)\|(?!\|)", code):
        start = m.end()
        end = re.search(r"[);}\n]", code[start:])
        end = start + end.start() if end else len(code)
        command = "".join(v for p, v in literals.items() if start <= p < end)
        found += script_dels(command, depth + 1)
        if coarse(command): found.append((coarse(command), [source]))
        # Invalid shell quoting in a pipe target must not abort the surrounding script scan.
        if m.group() == "|" and any(shell_reads_stdin(w) for w, _, _ in (segs(command) or [])):
            # print "rm /path" | "sh": the strings on the sending side are shell source.
            boundary = max(code.rfind(";", 0, m.start()), code.rfind("{", 0, m.start()), code.rfind("\n", 0, m.start()))
            for p, value in literals.items():
                if boundary < p < m.start(): found += script_dels(value, depth + 1)
    return [("awk command: " + what, [source] + paths) for what, paths in found]


def sed_dels(source, depth):
    """Skip addresses and s/y pattern/replacement data; only e executes shell text."""
    found, i = [], 0
    def delimited(pos, delimiter):
        while pos < len(source):
            if source[pos] == "\\": pos += 2; continue
            if source[pos] == delimiter: return pos + 1
            pos += 1
        return pos
    while i < len(source):
        c = source[i]
        if c.isspace() or c.isdigit() or c in ";,${}!": i += 1; continue
        if c == "#":
            i = source.find("\n", i)
            if i < 0: break
            continue
        if c == "/": i = delimited(i + 1, c); continue
        if c == "\\" and i + 1 < len(source): i = delimited(i + 2, source[i + 1]); continue
        if c in "sy" and i + 1 < len(source):
            delimiter = source[i + 1]
            start = i + 2
            middle = delimited(start, delimiter)
            end = delimited(middle, delimiter)
            flags = re.match(r"[^;\n}]*", source[end:]).group()
            if c == "s" and "e" in flags.split("w", 1)[0]:
                for text in (source[start:middle - 1], source[middle:end - 1]):
                    found += script_dels(text, depth + 1)
            i = end + len(flags); continue
        end = source.find("\n", i)
        if end < 0: end = len(source)
        if c == "e": found += script_dels(source[i + 1:end].strip(), depth + 1)
        elif c not in "aicw":
            i += 1; continue
        i = end
    return [("sed command: " + what, [source] + paths) for what, paths in found]


JQ_DEFINES = {"--arg": 2, "--argjson": 2, "--slurpfile": 2, "--rawfile": 2}


def jq_unresolved(args, outer_expansions=()):
    """Filter bindings, option-defined variables and builtins are jq text unless the enclosing
    shell expands them. Values supplied by --arg-like options are ordinary data."""
    names, rest, j = set(), [], 0
    while j < len(args):
        if args[j] in JQ_DEFINES and j + 2 < len(args):
            names.add(args[j + 1]); j += 3; continue
        rest.append(args[j]); j += 1
    result, filter_seen = [], False
    for x in rest:
        if x.startswith("-") or filter_seen:
            result.append(x); continue
        filter_seen = True
        # Strings and comments cannot introduce bindings. Destructuring may nest.
        source = re.sub(r'"(?:[^"\\]|\\.)*"|#[^\n]*', "", x)
        bound = set(re.findall(r"\bas\s+\$([A-Za-z_]\w*)", source))
        for m in re.finditer(r"\bas\s+([\[{])", source):
            stack, end = [m.group(1)], m.end()
            while end < len(source) and stack:
                c = source[end]
                if c in "[{": stack.append(c)
                elif c in "]}": stack.pop()
                end += 1
            if not stack: bound.update(re.findall(r"\$([A-Za-z_]\w*)", source[m.end():end]))
        for m in re.finditer(r"\bdef\s+\w+\s*\(([^)]*)\)\s*:", source):
            bound.update(re.findall(r"\$([A-Za-z_]\w*)", m.group(1)))
        known = (names | bound | {"ENV", "__loc__", "__prog_args", "ARGS"}) - set(outer_expansions) - getattr(x, "expansions", set())
        result.append(re.sub(r"\$([A-Za-z_]\w*)", lambda m: "" if m.group(1) in known else m.group(0), x))
    return result


def script_dels(text, depth=0, inspect_unknown=True, outer_expansions=()):
    """Deletes in a shell text that runs on the remote side: [(what, paths)]."""
    found = []
    if not text.strip(): return found
    if depth > 3: return [("commands are too deeply nested; recursion limit, INCOMPLETE", [])]
    code, bodies = heredocs(text)
    uncertainty = shell_uncertainty(code)
    if uncertainty: return [(uncertainty, [])]
    ss = segs(code, bodies, track_expansions=True)
    if ss is None: return [("the command could not be parsed", [])]
    for sub in live_subs(code):
        found += script_dels(sub, depth + 1, inspect_unknown, outer_expansions)
    plain = re.sub(r"[\"\x27\\]", "", text)
    spells = SPELLS.search(plain) or LOADS.search(plain)
    for k, (w, pre, red) in enumerate(ss):
        i = remote_command_start(w, inspect_paths=inspect_unknown)
        if i is None: continue
        b, args = os.path.basename(w[i]), w[i + 1:]
        fed = any(os.path.basename(x) in ("xargs", "parallel") for x in w[:i])
        expansions = set(outer_expansions).union(*(getattr(a, "expansions", set()) for a in args))
        if w[i] != "[" and re.search(r"[$`*?\[]", w[i]):
            found.append(("part of the remote command could not be resolved", []))
        if b in {"jq", "yq"} and any(re.search(r"[$`]", a) for a in jq_unresolved(args, outer_expansions)):
            found.append(("the filter script could not be resolved", []))
        if inspect_unknown and remote_script_path(w[i]) and (spells or not MENU_WORD.fullmatch(w[i])):
            found.append(("the guard cannot read a script stored on the remote host", [w[i]]))
        elif b in DEL_VERBS:
            paths = [shlex.quote(x) if re.search(r"\s", x) else x for x in operands(args)]
            if fed and piped(pre) and k > 0: paths.append("(names from: " + " ".join(ss[k - 1][0]) + ")")
            elif fed: paths.append("(names from stdin)")
            found.append((b, paths))
        elif b in ("find", "gfind"):
            if FIND_DELETE_OPTION in args: found.append(("find -delete", [" ".join(w[i:])]))
            for n, a in enumerate(args):
                if a in ("-exec", "-execdir", "-ok", "-okdir"):
                    sub = []
                    for y in args[n + 1:]:
                        if y in (";", "+"): break
                        sub.append(y)
                    for what, _ in script_dels(join(sub), depth + 1, inspect_unknown, expansions):
                        found.append(("find " + a + " " + what, [" ".join(w[i:])]))
        elif b == "fd":
            for n, a in enumerate(args):
                if a in ("-x", "--exec", "-X", "--exec-batch"):
                    sub = args[n + 1:]
                    if ";" in sub: sub = sub[:sub.index(";")]
                    for what, _ in script_dels(join(sub), depth + 1, inspect_unknown, expansions):
                        found.append(("fd " + a + " " + what, [" ".join(w[i:])]))
                    break
        elif b == "git":
            r = remote_git(args)
            if r: found.append((r, [" ".join(w[i:])]))
        elif b == "rsync":
            dest, src, pos = rsync_dels(args)
            # A remote destination (or source) is reported by the nested remote scan below, with the
            # host that really loses the files; only a delete on THIS host is reported here.
            far = lambda p: is_remote(p) or p.startswith("rsync://")
            here = (dest and len(pos) > 1 and not far(pos[-1])) or (src and any(not far(p) for p in pos[:-1]))
            if here and len(pos) > 1: found.append(("rsync with a deleting option", [" ".join(w[i:])]))
        elif b in ("tar", "gtar", "bsdtar"):
            if any(a.startswith(TAR_REMOVE_OPTION) for a in args):
                found.append(("tar --remove-files (deletes what it archived)", [" ".join(w[i:])]))
        elif b == "zip":
            if any(a == "--move" or ZIP_MOVE_OPTION.match(a) for a in args):
                found.append(("zip -m (deletes what it archived)", [" ".join(w[i:])]))
        elif b in ("su", "runuser", "flock"):
            for n, a in enumerate(args[:-1]):
                if a in ("-c", "--command", "--session-command"):
                    found += script_dels(args[n + 1], depth + 1, inspect_unknown, expansions); break
        elif b == "eval":
            found += script_dels(" ".join(args), depth + 1, inspect_unknown, expansions)
        elif b == "trap" and operands(args):
            found += [("trap: " + what, p) for what, p in script_dels(operands(args)[0], depth + 1, inspect_unknown, expansions)]
        elif b in SHELL_NAMES:
            kind, source = shell_input(w[i:])
            if kind == "command":
                found += script_dels(source, depth + 1, inspect_unknown, expansions)
            elif kind == "stdin":
                for _, t in stdin_texts(ss, k, REMOTE_FILE):
                    if t: found += script_dels(t, depth + 1, inspect_unknown)
                    elif t is None: found.append(("the guard cannot read remote shell input", []))
            elif kind == "file" and inspect_unknown and source != "/dev/null":
                found.append(("the guard cannot read a script stored on the remote host", [source]))
        elif b in ("awk", "gawk", "mawk", "sed"):
            for source in filter_sources(b, args):
                found += sed_dels(source, depth) if b == "sed" else awk_dels(source, depth)
        elif INTERP.match(" " + b):
            files = []
            code_text = interpreter_source(b, args, files)
            for path in files:
                found.append(("the guard cannot read a script stored on the remote host", [path]))
            if code_text is None:
                inputs = stdin_texts(ss, k, REMOTE_FILE)
                if any(t is None for _, t in inputs): found.append(("the guard cannot read interpreter input", []))
                code_text = "\n".join(t or "" for _, t in inputs)
            found += interp_code_dels(b, code_text)
    # Scan the complete payload so nested remote tools retain heredocs/pipelines too.
    # Files named here live on the SSH host and must never be read from the local cwd.
    found += [(what + " (on " + h + ", through this host)", p)
              for h, what, p in remote_findings(text, REMOTE_FILE, depth + 1)]
    return found


def is_remote(p):
    return bool(re.match(r"^(?:[^/\s:\[]*\[[^\]]+\]|[^/\s:]+):", p))


def rsync_host(p):
    m = re.match(r"^rsync://(?:[^@/]*@)?(\[[^\]]+\]|[^/:]+)", p) or re.match(r"^((?:[^@/\s]*@)?\[[^\]]+\]):", p)
    return m.group(1) if m else p.split(":")[0]


def ftp_dels(tool, host, label, t):
    """Deleting commands and final host in sftp or lftp command text. lftp separates commands
    with ; && || too, and `open` changes the host the rest runs on."""
    out = []
    for line in t.split("\n"):
        for c in (re.split(r";|&&?|\|\|", line) if tool == "lftp" else [line]):
            if tool == "lftp": c = re.sub(r"^\s*queue\s+", "", c)
            cw = c.split()
            if tool == "lftp" and len(cw) > 1 and cw[0] in ("open", "connect"): host = cw[-1]; continue
            m = re.match(r"^\s*[-@]?\s*(?:glob\s+(?:-\S+\s+)*)?(rm|rmdir|mrm|mdelete|delete|mrmdir)\b\s*(.*)", c)
            if m: out.append((host, tool + " " + m.group(1) + " (in " + label + ")", [m.group(2).strip()]))
            # lftp mirror -R uploads; with --delete (-e) it removes what the local side does not have
            elif re.match(r"^\s*mirror\b", c) and re.search(r"\s(--delete\b|-[A-Za-z]*e)", c) and re.search(r"\s(--reverse\b|-[A-Za-z]*R)", c) \
                    and not re.search(r"\s--dry-run\b|\s--just-print\b", c):
                out.append((host, "lftp mirror --reverse --delete removes whatever the local side does not have", [c.strip()]))
    return out, host


def option_end(args, valued):
    i = 0
    while i < len(args) and args[i].startswith("-") and args[i] != "-":
        if args[i] == "--": return i + 1
        i += remote_opt_width(args[i], valued) if args[i].startswith("--") else opt_width(args[i], valued)
    return min(i, len(args))


TMUX_KEYS = re.compile(
    r"(?:[CMS]-\S+|\^\S+|0x[0-9a-f]+|F(?:[1-9]|1[0-2])|(?:IC|DC|Insert|Delete|Home|End|NPage|PPage|"
    r"PageUp|PageDown|PgUp|PgDn|BTab|BSpace|Escape|Up|Down|Left|Right|"
    r"KP[0-9/*+.\-]|Mouse\w+|Wheel(?:Up|Down)\w*|DoubleClick\w+|TripleClick\w+|"
    r"SecondClick\w+|Drag\w+|FocusIn|FocusOut|PasteStart|PasteEnd|User\d+|Any|None|"
    r"\[[A-Z0-9]+\]))", re.I
)
TMUX_LAUNCH_OPTIONS = {
    "new-window": "ceFnt",
    "new-session": "cefFnstxy",
    "split-window": "BceFlmpRsStT",
    "run-shell": "cdt",
    "respawn-pane": "cet",
    "display-popup": "bcdehsStTwxy",
}
TMUX_ALIASES = {
    "send": "send-keys", "neww": "new-window", "new": "new-session",
    "splitw": "split-window", "run": "run-shell", "respawnp": "respawn-pane", "popup": "display-popup",
}


def tmux_input(args):
    """Reconstruct text typed by send-keys, or return None for malformed hex input."""
    i, literal, hex_input = 0, False, False
    while i < len(args) and args[i].startswith("-") and args[i] != "-":
        a = args[i]
        if a == "--":
            i += 1
            break
        for flag in a[1:]:
            if flag in "cNt": break         # the rest is an attached option value
            if flag in "MX": return ""     # mouse events or copy mode
            literal |= flag == "l"
            hex_input |= flag == "H"
        i += opt_width(a, {"-c", "-N", "-t"})
    if hex_input:
        if any(not re.fullmatch(r"[0-9a-fA-F]{1,2}", a) for a in args[i:]):
            return None
        typed = bytes(int(a, 16) for a in args[i:])
        return typed.decode("latin-1").replace("\r", "\n")
    keys = {"space": " ", "enter": "\n", "kpenter": "\n", "tab": "\t",
            "c-c": "\n", "c-u": "\n", "c-m": "\n", "c-j": "\n"}
    # Line resets and submissions separate commands. Other named keys separate words.
    return "".join(args[i:] if literal else
                   (keys.get(a.lower(), " " if TMUX_KEYS.fullmatch(a) else a) for a in args[i:]))


def terminal_target(args, tool):
    flags = {"-t"} if tool == "tmux" else {"-S", "-p"}
    target = "?"
    for i, a in enumerate(args):
        if a in flags and i + 1 < len(args): target = args[i + 1]
        elif any(a.startswith(f) and len(a) > 2 for f in flags): target = a[2:]
    return target


def screen_command_start(args):
    # Reattach selectors have optional session operands, unlike ordinary option values.
    # An explicit control marker identifies a control invocation regardless of selectors.
    i = args.index("-X") + 1 if "-X" in args else 0
    return i + option_end(args[i:], {"-S", "-p", "-c", "-t", "-s", "-e", "-h", "-T"})


def screen_input(args):
    i = screen_command_start(args)
    if "-X" in args[:i] and args[i:i + 1] == ["stuff"] and i + 1 < len(args):
        return args[i + 1].replace("\r", "\n")
    return ""


FN_NAME = r"[^\s(){};&|]+"
FN_DEF = re.compile(r"(?:^\s*|[;\n&|{}]\s*|\bfunction\s+)(" + FN_NAME + r")\s*\(\s*\)|\bfunction\s+(" + FN_NAME + r")")
ALIAS_DEF = re.compile(r"(?:^|[;\n&|{}])\s*(?:(?:command|builtin)\s+(?:-p\s+)?)?alias\s+([^\s=]+)=(\S*)")
# A function or alias matters to a remote command when its body parses to a transport, a launcher, a
# directory change or an unreadable command word (fn_relevant), when its name is one, when it calls itself
# or another such function, or when it is called with a launcher among its arguments.
FN_TRANSPORT = re.compile(r"(?<![\w.-])(?:ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen|pssh|parallel-ssh|pscp|prsync|pdsh|clush|sshpass)(?!\w)|ssh://|sftp://")


def fn_body(plain, text, end):
    """The text of the body that starts at plain[end:]: a brace or parenthesis group, else the rest."""
    j = end
    while j < len(plain) and plain[j] in " \t\n": j += 1
    if j < len(plain) and plain[j] in "{(":
        o, c, d, k = plain[j], "}" if plain[j] == "{" else ")", 0, j
        while k < len(plain):
            d += (plain[k] == o) - (plain[k] == c)
            if d == 0: return text[j + 1:k]
            k += 1
        return text[j + 1:]
    return text[j:]


def shell_uncertainty(text, strict=True):
    """Recognise declarations, never expand aliases or execute function bodies.
    Bash permits function names beyond POSIX identifiers, including hyphens.
    A backslash suppresses alias expansion, not function lookup; command/builtin
    skip functions. None of those spellings makes a declaration safe to emulate.
    strict: any declaration counts (a remote command text). Otherwise, in the local text, only a
    declaration that can matter to a remote command does: its body holds a transport word, a launcher
    or a directory change, its name is one, or it is called with a transport word among its arguments."""
    masked = quoted_mask(text)
    plain = "".join(" " if masked[i] else c for i, c in enumerate(text))
    if strict:
        if re.search(r"(?:^\s*|[;\n&|{}]\s*|\bfunction\s+)[^\s(){};&|]+\s*\(\s*\)", plain) or re.search(r"\bfunction\s+[^\s(){};&|]+", plain):
            return "a shell function is defined; what it sends could not be resolved"
        if re.search(r"(?:^|[;\n&|{}])\s*(?:(?:command|builtin)\s+(?:-p\s+)?)?alias\s", plain):
            return "a shell alias is defined; what it sends could not be resolved"
        return None
    fns = [(m.group(1) or m.group(2), fn_body(plain, text, m.end())) for m in FN_DEF.finditer(plain)]
    als = []
    for m in ALIAS_DEF.finditer(plain):
        value = text[m.start(2):m.end(2)]
        if value[:1] in "\x27\"":      # the quoted value, in the original text
            e = text.find(value[0], m.start(2) + 1)
            value = text[m.start(2) + 1:e if e > 0 else len(text)]
        als.append((m.group(1), value))

    def called_with_launcher(name):
        call = re.compile(r"(?:^|[;&|({\n])\s*[\"\x27]?" + re.escape(name) + r"[\"\x27]?\s+([^;&|\n]*)")
        return any(re.search(r"(?:^|\s)[\"\x27]?(?:\S*/)?(?:" + "|".join(sorted(map(re.escape, STARTERS), key=len, reverse=True)) + r")(?![\w.-])", c.group(1))
                   for c in call.finditer(text))

    named = lambda n: n in STARTERS or bool(FN_TRANSPORT.search(n))
    flagged_f = {n for n, body in fns if named(n) or fn_relevant(body) or called_with_launcher(n)
                 or re.search(r"(?:^|[;&|({\n])\s*[\"\x27]?" + re.escape(n) + r"(?![\w-])", body)}
    flagged_a = {n for n, value in als if named(n) or fn_relevant(value) or called_with_launcher(n)}
    again = True
    while again:      # a function that calls a flagged function or alias is flagged as well
        again = False
        for n, body in fns:
            if n not in flagged_f and any(re.search(r"(?:^|[;&|({\n])\s*[\"\x27]?" + re.escape(x) + r"(?![\w-])", body) for x in flagged_f | flagged_a):
                flagged_f.add(n); again = True
    if flagged_f: return "a shell function is defined; what it sends could not be resolved"
    if flagged_a: return "a shell alias is defined; what it sends could not be resolved"
    return None


def fn_relevant(body):
    """Whether a function body or alias value can start a transport, a shell or another launcher, change the
    directory, or run a word the guard cannot read: the text is parsed, so `echo rsync` is data."""
    ss = segs(heredocs(body)[0])
    if ss is None: return True
    for w, _, _ in ss:
        i = remote_command_start(w)
        if i is None: continue
        b = os.path.basename(w[i])
        if re.search(r"[$`]", w[i]) or b in STARTERS or b in ("cd", "pushd", "popd", "eval", "source", "."): return True
        if b not in DATA_CMDS and any(not a.startswith("-") and os.path.basename(a) in STARTERS for a in w[i + 1:]): return True
    return False


TRANSPORTS = []
FINDING_TOOLS = {}


def finding_key(row):
    return row[0], row[1], tuple(row[2])


def deletion(row):
    return bool(re.search(r"^(?:rm|rmdir|unlink|shred|srm|find |fd |git |rsync |sftp |lftp |tar |zip |awk command:|sed command:|trap:)|code that deletes", row[1])) and not re.search(r"cannot read|could not|unresolved|INCOMPLETE", row[1])


def local_executable(path, cwd):
    """The text of a local file the shell would run by name, or "" for a file that is not shell
    (a binary, or a script with another interpreter), or None when the guard cannot know it."""
    p = resolve_path(path, cwd)
    if p is None: return None
    try:
        if not os.path.isfile(p): return None
        with open(p, "rb") as f: header = f.read(256)
    except OSError:
        return None
    if b"\0" in header: return ""
    if header.startswith(b"#!") and not re.match(rb"^#!\s*(?:/\S*/)?(?:env\s+(?:-\S+\s+)*)?(?:sh|bash|zsh|dash|ksh|fish|csh|tcsh)(?:\s|$)", header):
        return ""
    return read_local(path, cwd)


TRANSPORT_NAMES = {"ssh", "autossh", "mosh", "sftp", "lftp", "rsync", "tmux", "screen"}
TRANSPORT_WORD = re.compile(r"\b(?:ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen)\b")
PSSH_LIKE = {"parallel-ssh", "pssh", "pscp", "prsync", "pslurp", "pnuke", "pdsh", "pdcp", "clush", "dsh", "rsh", "remsh",
             "mssh", "cssh", "csshx", "assh"}
LAUNCHERS = {"eval", "su", "runuser", "script", "sg", "sudo", "doas", "env", "nohup", "nice", "timeout", "gtimeout", "time",
             "exec", "command", "builtin", "xargs", "parallel", "watch", "stdbuf", "setsid", "ionice", "flock",
             "caffeinate", "sshpass", "docker", "curl"}
STARTERS = TRANSPORT_NAMES | PSSH_LIKE | SHELL_NAMES | LAUNCHERS
STARTER_LINE = re.compile(r"\s*(?:\w+=\S*\s+)*(?:\S*/)?(?:" + "|".join(sorted(map(re.escape, STARTERS), key=len, reverse=True)) + r")(?![\w.-])")
C_LAUNCH = {"su", "runuser", "flock", "script", "sg"}
# Commands that name or print words, never run them: a transport word among their arguments is data.
DATA_CMDS = (NOISE - {"find", "gfind", "fd", "docker", "docker-compose", "podman", "podman-compose", "nerdctl"}) | {
    "cd", "export", "unset", "pwd", "true", "false", "sleep", "touch", "mkdir", "cp", "mv", "ln", "chmod", "chown", "chgrp",
    "open", "code", "vim", "vi", "nano", "emacs", "gh", "wget", "scp", "systemctl", "service", "pkill", "killall", "kill",
    "launchctl", "read", "local", "declare", "set", "shift", "wait", "exit", "return", "ssh-keygen", "ssh-add",
    "ssh-keyscan", "ssh-copy-id", "which", "cmp", "basename", "dirname", "realpath", "readlink", "date",
    "ping", "dig", "host", "nslookup", "nc", "ncat", "telnet", "openssl", "base64", "md5", "md5sum", "shasum", "sha256sum"}
HANDLED = TRANSPORT_NAMES | PSSH_LIKE | SHELL_NAMES | {"find", "gfind", "fd", "eval", "source", ".", "curl", "docker",
                                                       "cd", "pushd", "popd", "sshpass"}
TOOL_NAMES = TRANSPORT_NAMES | PSSH_LIKE | {"docker", "curl"}
REACH = [False]       # a transport is reachable by a path the traversal could not name as a plain command


def sc(cwd):
    """The directory for input redirections and batch files: a cd is not followed there."""
    return MOVED if isinstance(cwd, Chg) else cwd


def unreadable(src, cwd):
    return ("?", "a local script cannot read: " + ("working directory changed" if changed(cwd) else "script path could not be resolved"), [src])


def c_values(args):
    """The command strings given to su/script/flock/sg style -c options."""
    vals = []
    for n, a in enumerate(args):
        if a == "--": break
        if a.startswith("--command="): vals.append(a.split("=", 1)[1])
        elif a in ("--command", "--session-command") and n + 1 < len(args): vals.append(args[n + 1])
        elif re.fullmatch(r"-[A-Za-z]*c", a) and n + 1 < len(args): vals.append(args[n + 1])
    return vals


def env_splits(w, i):
    """The command lines handed to env -S / --split-string, with the words after them."""
    res = []
    for j in range(len(w) if i is None else i):
        if os.path.basename(w[j]) != "env": continue
        k = j + 1
        while k < len(w):
            a = w[k]
            if a in ("-S", "--split-string") and k + 1 < len(w):
                res.append(w[k + 1] + " " + join(w[k + 2:])); break
            if a.startswith("--split-string="):
                res.append(a.split("=", 1)[1] + " " + join(w[k + 1:])); break
            if a.startswith("-S") and len(a) > 2:
                res.append(a[2:] + " " + join(w[k + 1:])); break
            if a in ("-u", "-C", "-P", "--unset", "--chdir"): k += 2; continue
            if a.startswith("-") or re.match(r"[A-Za-z_]\w*=", a): k += 1; continue
            break
    return res


def cd_target(b, args, cwd):
    """The directory a literal cd/pushd names, or None when the guard cannot follow it."""
    if b == "popd" or cwd is REMOTE_FILE: return None
    # pushd -n changes only the stack; leave that form unresolved, not a simulated cd.
    a = [x for x in args if x != "--" and not re.fullmatch(r"-[PLe@]+", x)]
    if not a: return (HOME_DIR if HOME_OK[0] else None) if b == "cd" else None
    if len(a) != 1 or a[0] == "-" or re.fullmatch(r"[+-]\d+", a[0]): return None
    p = expand_word(a[0], cwd)
    if p is None: return None
    if not os.path.isabs(p):
        if cwd is MOVED: return None
        p = os.path.join(str(cwd) or ".", p)
    return os.path.normpath(p)


def scan_args(args, cwd, depth):
    """Words of a command the guard has no model for. A transport, shell or launcher word among them
    starts a command line of its own (torsocks ssh ..., ssh-agent bash -c ..., op run -- ssh ...), and so
    does a string word that begins like one (watch "ssh ..."). Findings are those of that command line."""
    out = []
    for n, a in enumerate(args):
        if not a.startswith("-") and os.path.basename(a) in STARTERS:
            return out + remote_findings(join(args[n:]), cwd, depth + 1)
        if re.search(r"\s", a) and STARTER_LINE.match(a):
            out += remote_findings(a, cwd, depth + 1)
    return out


def payload_scan(args, depth):
    """Delete findings of a remote command carried by a tool whose option syntax the guard does not model
    (pssh, docker exec): every word that is not an option may begin the command."""
    for n in range(len(args)):
        if args[n].startswith("-") and args[n] != "--": continue
        r = script_dels(join(args[n:]), depth + 1, False)
        if not r and re.search(r"\s", args[n]): r = script_dels(args[n] + " " + join(args[n + 1:]), depth + 1, False)
        if r: return r
    return []


def docker_host(front, hosts, selectors, earlier):
    """The ssh:// host a docker command goes to: its own -H, a DOCKER_HOST in front of it, or the one set
    earlier on the line when the command names no destination itself. A DOCKER_CONTEXT in front is none:
    docker lets DOCKER_HOST win over it."""
    env = [x[12:] for x in front if x.startswith("DOCKER_HOST=")]
    if not (env or selectors or ("-u", "DOCKER_HOST") in zip(front, front[1:])): env = [earlier]
    return next((x for x in hosts + env if x.startswith("ssh://")), None)


def curl_quotes(args):
    """The -Q/--quote command strings and -X/--request verbs of a curl call."""
    vals = []
    for n, a in enumerate(args):
        if a in ("-Q", "--quote", "-X", "--request") and n + 1 < len(args): vals.append(args[n + 1])
        elif a.startswith("--quote=") or a.startswith("--request="): vals.append(a.split("=", 1)[1])
        elif re.match(r"-[QX].", a): vals.append(a[2:])
    return vals


# Candidate transports at command boundaries, in quoted payloads, or after launchers.
# Neither this filter nor its Perl twin interprets script statements.
def script_logical_lines(text):
    """Linear comment stripping and continuation joining; heredocs are ordinary lines."""
    text = text.replace("\r\n", "\n").replace("\\\n", "")
    quote, escaped, comment, line = "", False, False, []
    for c in text:
        if c == "\n":
            yield "".join(line)
            line, comment, escaped = [], False, False
            continue
        if comment: continue
        if escaped: escaped = False
        elif c == "\\" and quote != "\x27": escaped = True
        elif quote:
            if c == quote: quote = ""
        elif c in "\x27\"": quote = c
        elif c == "#" and (not line or line[-1].isspace()):
            comment = True
            continue
        line.append(c)
    yield "".join(line)


FLOOR_TRANSPORT_WORD = re.compile(r"(?<![\w.-])(?:" +
    "|".join(sorted(TRANSPORT_NAMES | PSSH_LIKE, key=len, reverse=True)) + r")(?![\w.-])")
FLOOR_DELETE_WORD = re.compile(r"(?<![\w.-])(?:" + "|".join(sorted(DEL_VERBS)) + r")(?![\w.-])")


# Twins of the Perl hits_new: only when nothing else in the script is in a position the first filter knows.
NEW_ONLY = [os.environ.get("RD_NEW") == "1"]
CLIENT = r"(?:[^\s;&|()]*/)?(?:ssh|autossh|mosh|sftp|lftp|rsync|tmux|screen|parallel-ssh|pssh|pscp|prsync|pdsh|clush)(?=\s+[^\s;&|)])"
BETWEEN = r"(?:(?:!|sudo|doas|env|exec|command|nohup|time|timeout|nice|[A-Za-z_]\w*=\S*|-\S+|\d+\w?)\s+){0,8}"
PREFIX = "caffeinate|gtimeout|doas|ionice|stdbuf|setsid|chronic|unbuffer|chrt|taskset|torsocks|torify|proxychains4?|systemd-run|coproc|parallel|flock|op"


RUNS = re.compile(r"(?:^|[;&|({!]|\b(?:then|do|else|if|elif|while|until)\s)\s*(?:(?:exec|eval|command(?:\s+-p)?|(?:sudo|env|time|nohup|nice|timeout|gtimeout|caffeinate)(?:\s+(?:-[ugnk]\s+[\w.-]+|-\S+|\d+\w?|\w+=\S*)){0,6}|(?:ba|z|da|k)?sh\s+-\w*c)\s+){0,4}[\x27\x22]?\$\{?[@*]", re.M)


def new_positions(text):
    """A test for one line of this script."""
    names = [PREFIX]
    for m in re.finditer(r"(?ms)(?:^|[;&|{}])[ \t]*(?:function\s+)?([A-Za-z_][\w.-]*)\s*\(\s*\)\s*(?=([{(].{0,3000}))", text):
        body = re.match(r"[^\n]*[})][ \t]*(?=[;&|\n]|\Z)", m[2]) or re.match(r"(?s).*?\n[ \t]*[})]", m[2])
        if RUNS.search(body.group() if body else m[2]): names.append(re.escape(m[1]))
    names = "|".join(names)
    direct, prefix = re.compile(r"(?:\)|(?<![\w-])elif\s|(?<![\w=!])!\s)\s*" + BETWEEN + CLIENT), re.compile(r"(?<![\w./-])(?:" + names + r")(?=\s)")
    client = re.compile(r"\s" + CLIENT)
    return lambda line: bool(direct.search(line) or any(m and client.search(c, m.end()) for c in re.split(r"[;&|()]", line) for m in [prefix.search(c)]))


def script_transport_hit(text):
    """Linear twin of the Perl candidate filter, never a permission decision."""
    if NEW_ONLY[0]: return any(map(new_positions(text), script_logical_lines(text)))
    position, quoted, launcher = True, False, False
    for line in script_logical_lines(text):
        position, launcher = True, False
        for token in re.findall(r"[;&|({`\"\x27]|[^\s;&|({`\"\x27]+", line):
            if token in ";&|({`\"\x27":
                position, launcher = True, False
                if token in "\x27\"": quoted = not quoted
                continue
            word = token.rstrip(")\\")
            if (position or quoted or launcher) and ":" not in word and os.path.basename(word) in TRANSPORT_NAMES | PSSH_LIKE:
                return True
            if position and (re.match(r"[A-Za-z_]\w*=", word) or word.startswith("-") or word.isdigit()): continue
            position = word in {"then", "do", "else", "if", "while", "until", "exec", "sudo", "env", "command",
                                "nohup", "time", "timeout", "nice", "xargs", "watch", "sshpass"}
            launcher |= position
    return False


# A listing form sends nothing, and a name reserved for documentation and tests (RFC 2606, RFC 6761) resolves nowhere.
# localhost and *.localhost do not count: a delete there is on this machine and skips the Trash. No line of a script is
# excused when anything in it could send such a name elsewhere: a word that starts like an ssh option for a file, a setting or
# a jump host (-F, -o, -J), wherever it stands (only the shell's own set and shopt lines are left out), a proxy setting,
# RSYNC_RSH, GIT_SSH, or a function or alias that has a client's name. The same holds for the call that runs it.
RESERVED = r"(?:[\w.-]+@)?(?:[\w-]+\.)*(?:example\.(?:com|net|org)|[\w-]+\.(?:example|test|invalid))"
HARMLESS = re.compile(
    r"(?<![\w.-])(?:tmux\s+(?:ls|has-session|list-[a-z]+)(?![\w-])|(?:(?:ssh|tmux)\s+-V|(?:rsync|tmux|screen|mosh)\s+--version|screen\s+-ls)(?![\w-])"
    r"|(?:ssh|sftp|mosh)(?:\s+-(?:[46AaCqTtvx]+|[lp]\s*[\w.-]+))*\s+[\x27\"]?" + RESERVED + r"(?=[\x27\"\\]*(?:[\s;|&):]|$))(?![\x27\"\\]*\s+[\x27\"\\]*[-$`])"
    r"|(?:ssh|sftp|rsync)://" + RESERVED + r"(?=[\x27\"\\]*(?:[\s;|&):/]|$)))")
REDIRECTING = re.compile(r"RSYNC_RSH|GIT_SSH|/etc/hosts|ssh_config|\.ssh/config|(?i:proxy(?:command|jump)|hostname[ \t=])"
                         r"|(?<![\w-])(?:auto)?(?:ssh|sftp|mosh|rsync|tmux)\s*\(\s*\)|\b(?:function|alias)\s+(?:auto)?(?:ssh|sftp|mosh|rsync|tmux)(?![\w-])")


def redirecting(text):
    lines = "\n".join(re.sub(r"^\s*(?:set|shopt)(?:\s+[-+]?[a-z]+)+\s*(?=$|[;&|])", "", line) for line in script_logical_lines(text))
    return bool(REDIRECTING.search(text) or re.search(r"(?<![\w<-])-[46AaCGgKkMNnqsTtVvXxYy]*[FoJ]", lines))


def reserved_rsync(m):
    """A whole rsync command, up to the end of its line: nothing where every far side is a reserved name."""
    words = [w.strip("\x27\"\\()") for w in m.group().split()[1:]]
    far = [w for w in words if ":" in w]
    plain = not re.search(r"[$`;|&]", m.group()) and not any(re.match(r"--(?:rsh|rsync-path|remote-option)|-\w*[eM]", w) for w in words)
    return " " if plain and far and all(re.match(r"(?:rsync://)?" + RESERVED + r"[:/]", w) for w in far) else m.group()


def local_script_findings(text):
    """Only a literal transport and delete on the same logical line count.
    No shell parser, variable resolution, recursion or uncertainty findings here.
    """
    excused = not redirecting(text) and not redirecting(ORIG)
    position = new_positions(text) if NEW_ONLY[0] else None
    for line in script_logical_lines(text):
        if position and not position(line): continue
        seen = re.sub(r"(?<![\w.-])rsync\s.*", reserved_rsync, HARMLESS.sub(" ", line)) if excused and not re.search(r"\\;|;[\x27\"]|#\(", line) else line
        transports = list(FLOOR_TRANSPORT_WORD.finditer(seen))
        if not transports: continue
        words = re.findall(r"[\w./:-]+", line)
        vocab = set(words)
        destructive = bool(FLOOR_DELETE_WORD.search(line) or DEL_API.search(line)
                           or FIND_DELETE_OPTION in vocab or TAR_REMOVE_OPTION in vocab
                           or vocab & RSYNC_SOURCE_OPTIONS
                           or any(RSYNC_DELETE_OPTION.match(w) for w in words))
        # These helpers share the typed parser's option and git deletion vocabulary.
        dest, src, pos = rsync_dels(words[words.index("rsync") + 1:]) if "rsync" in vocab else (False, False, [])
        destructive |= dest or src
        if "git" in vocab: destructive |= bool(remote_git(words[words.index("git") + 1:]))
        if "zip" in vocab: destructive |= any(w == "--move" or ZIP_MOVE_OPTION.match(w) for w in words)
        # Generic delete/remove words count only in file-transfer or menu contexts.
        if vocab & {"sftp", "lftp"}: destructive |= bool(vocab & {"rm", "rmdir", "mrm", "mdelete", "delete", "mrmdir"})
        if ":delete" in vocab or (any(re.fullmatch(r"/[^/.\s]+", w) for w in words)
                and vocab & {"remove", "delete", "reset-configuration", "erase", "format"}): destructive = True
        # A literal rsync pull or local copy deletes locally. Unresolved operands are
        # not expanded; only a plainly local deleting side is excluded.
        plain_rsync = re.match(r"^\s*(?:[^\s:]+/)?rsync\s", line) and not re.search(r"[$`;&|(){}\x27\"]", line)
        if plain_rsync and {m.group() for m in transports} == {"rsync"} and (dest or src) and len(pos) > 1:
            far = lambda p: is_remote(p) or p.startswith("rsync://")
            if not ((dest and far(pos[-1])) or (src and any(far(p) for p in pos[:-1]))): continue
        if destructive:
            row = ("?", "code that deletes (local script lexical floor)", [line])
            FINDING_TOOLS[finding_key(row)] = transports[0].group()
            return [row]
    return []


LOCAL_SCRIPT_FINDINGS = []
RUN_SUFFIX = (".sh", ".bash", ".zsh", ".ksh", ".dash", ".command")
RUN_BEFORE = {"bash", "sh", "zsh", "ksh", "dash", "source", ".", "exec", "xargs", "parallel", "nohup", "sudo", "env", "time", "timeout"}


def runnable(p, prev, word):
    """A file this line could run: executable, a shell-script name, or the operand of a shell or launcher.
    A bare word (no slash) is never run from the directory by PATH lookup, so the executable bit counts
    only for a word with a slash: prose like "megavibe" must not match ./megavibe (2026-12-11)."""
    if os.path.basename(prev or "") in RUN_BEFORE or p.endswith(RUN_SUFFIX): return True
    return ("/" in word or "$" in word) and os.access(p, os.X_OK)


def files_hit(text, cwd):
    """The shell prefilter's question for a machine without perl: does a local file this text names (a
    script, or a list of scripts, relative to the directory or a directory a cd names, or under ~ or
    $HOME) use a transport outside a comment? A superset of what the command can run, never a verdict."""
    import glob
    words = [x[1:-1] if x[:1] in "\x27\"" and x[-1:] == x[:1] else x for x in re.findall(r"\x27[^\x27]*\x27|\"[^\"]*\"|[^\s;&|<>()]+", text)]
    allw = []
    for x in words:
        allw.append(x)
        if re.search(r"[\s;&|<>()`\"\x27]", x): allw += [y for y in re.split(r"[\s;&|<>()`\"\x27]+", x) if y]
    var, multi = {}, {}
    for x in allw:
        m = re.match(r"([A-Za-z_]\w*)=(.+)$", x, re.S)
        if m: var[m.group(1)] = m.group(2)
    for n in range(len(allw) - 2):
        if allw[n] == "for" and allw[n + 2] == "in":
            vals = []
            for y in allw[n + 3:]:
                if y == "do": break
                vals.append(y)
            multi[allw[n + 1]] = vals

    def xps(p):
        r = [p]
        for _ in range(2):
            nxt = []
            for q in r:
                m = re.search(r"\$(?:\{(\w+)\}|(\w+))", q)
                nm = (m.group(1) or m.group(2)) if m else None
                vals = multi.get(nm) or ([var[nm]] if nm in var else [])
                if m and vals and nm not in ("HOME", "PWD"):
                    nxt += [q[:m.start()] + v + q[m.end():] for v in vals]
                else: nxt.append(q)
            r = nxt[:20]
        return r

    def xp(p):
        m = re.match(r"^(\$HOME|\$\{HOME\}|~|\$PWD|\$\{PWD\}|~\+)(?=/|$)", p)
        if m:
            base = (str(cwd) or os.getcwd()) if m.group(1) in ("$PWD", "${PWD}", "~+") else HOME_DIR
            p = base + p[len(m.group(1)):]
        return None if p.startswith("~") or re.search(r"[$`]", p) else p

    base0 = cwd or "."
    bases = [base0]
    for n, x in enumerate(allw):
        if x in ("cd", "pushd"):
            j = n + 1
            while j < len(allw) and (allw[j] == "--" or re.fullmatch(r"-[PLe@]+", allw[j]) or (x == "pushd" and allw[j] == "-n")):
                j += 1
            for t in (allw[j:j + 1] + ["~"]):
                for e in xps(t):
                    p = xp(e)
                    if p is None:
                        bases.append(os.path.join(base0, ".."))
                        try: bases += [os.path.join(base0, d) for d in sorted(os.listdir(base0)) if not d.startswith(".") and os.path.isdir(os.path.join(base0, d))][:40]
                        except OSError: pass
                    elif p:
                        bases += [p] if os.path.isabs(p) else [os.path.join(c, p) for c in list(bases)]
            bases = bases[:64]

    def hit(p):
        try:
            if not os.path.isfile(p) or os.path.getsize(p) > 1 << 20: return None
            with open(p, errors="replace") as fh: body = fh.read()
        except OSError:
            return None
        return None if "\0" in body[:256] else body

    def cands(x):
        out = []
        for e0 in xps(x):
            m = re.match(r"^(\$PWD|\$\{PWD\}|~\+)(?=/|$)", e0)
            for e in ([e0[:0] + b + e0[m.end():] for b in bases] if m else [e0]):
                p = xp(e)
                if not p or p.startswith("-"): continue
                for q in ([p] if os.path.isabs(p) else [os.path.join(b, p) for b in bases]):
                    out += glob.glob(q)[:20] if re.search(r"[*?\[]", q) else [q]
        return out

    seen, stats = 0, 0
    lists = re.search(r"\b(?:xargs|parallel)\b|\bwhile\s+(?:IFS=\S*\s+)?read\b", text)     # a file of script names fed to a runner
    for n, x in enumerate(allw):
        for p in cands(x):
            stats += 1
            if stats > 20000: return True
            body = hit(p)
            if body is None: continue
            run = runnable(p, allw[n - 1] if n else "", x)
            if not (run or lists): continue
            seen += 1
            if seen > 400: return True
            if run and script_transport_hit(body): return True
            ws = body.split()[:200]
            for m, y in enumerate(ws):
                for q in cands(y):
                    stats += 1
                    if stats > 20000: return True
                    b2 = hit(q)
                    if b2 is None or not runnable(q, ws[m - 1] if m else "", y): continue
                    seen += 1
                    if seen > 400: return True
                    if script_transport_hit(b2): return True
    return False


# programs that reach another machine, beyond the transports a function is searched for
OTHER_CLIENTS = re.compile(r"docker|podman|nerdctl|compose|curl|wget|scp|pdcp|ftp|kubectl|oc$|helm|gcloud|gsutil|aws$|az$|rclone|ansible|salt|fab$|cap$|vagrant|multipass|lxc|virsh")

RUNS_OTHERS = re.compile(r"(?:ba|z|da|k|mk|fi|tc|c)?sh[\d.]*|busybox|find|gfind|expect|make|gmake|just|task")      # beyond STARTERS


def own_words(args, pre, red):
    """The words of a command and the literal texts it is fed; None for a pipe or a file, which are not read here."""
    if piped(pre) or any(op.lstrip("0123456789") == "<" and v != "/dev/null" for op, v in red): return None
    return list(args) + [str(v) for _, v in red]


def spelled_program(word, args):
    """$D/run.sh, and $A where the call holds one plain A=tools/asks: only the folder is unknown, the program is not. Not
    for a client, and not where the command, or what it is fed, spells a delete: it may reach another machine in its own
    way. ARGS: its words and the texts redirected into it; None: it is fed something else."""
    if args is None: return False
    said = re.sub(r"[\"\x27\\]", "", " ".join(args))
    if SPELLS.search(said) or SPELLS.search(re.sub(r"(?:^|(?<=\s))-[A-Za-z]", " ", said)): return False      # -c"drop ..." too
    m = re.fullmatch(r"\$(?:\{(\w+)\}|(\w+))((?:/[\w.+@-]+)*)", word)
    if not m: return False
    name, tail = m.group(1) or m.group(2), m.group(3)
    values = re.findall(r"(?<![\w$])%s\+?=([^\s;&|)]*)" % name, ORIG)
    if any(FN_TRANSPORT.search(v) or OTHER_CLIENTS.search(v) for v in values): return False
    if not tail:
        value = values[0].strip("\x27\"") if len(values) == 1 else ""
        if not re.fullmatch(r"[\w~.+@-]*(?:/[\w.+@-]+)+", value): return False
        if re.search(r"(?<![\w-])(?:for|select|read|mapfile|readarray|printf)\b[^;\n]*\b%s\b" % name, ORIG): return False
        tail = value
    base = os.path.basename(tail)
    # written out, a client, a shell or a launcher (STARTERS) is read together with what it sends or runs
    if base in STARTERS or base in REMOTE_WRAPPER_VAL or RUNS_OTHERS.fullmatch(base): return False
    return not any(r.search(base) for r in (FN_TRANSPORT, OTHER_CLIENTS, SPELLS))


def remote_findings(text, cwd, depth=0):
    """Deletes or unresolved operations this text sends through a transport."""
    out = []
    if depth > 3:
        if TRANSPORT_WORD.search(text): REACH[0] = True
        return [("?", "commands are too deeply nested; recursion limit, INCOMPLETE", [])]
    code, bodies = heredocs(text)
    uncertainty = shell_uncertainty(code, False)
    if uncertainty:
        # HOTFIX 2026-12-11: only when this text names a transport, as at the two sites beside it.
        if TRANSPORT_WORD.search(code): REACH[0] = True
        if not SECOND[0]:
            AGAIN[0] = True
            return [("?", uncertainty, [])]
    ss = segs(code, bodies, track_expansions=True)
    if ss is None:
        if TRANSPORT_WORD.search(code): REACH[0] = True
        return [("?", "the command could not be parsed", [])]
    start_cwd, values = cwd, {}
    for sub in [] if SECOND[0] else live_subs(code):
        out += remote_findings(sub, cwd, depth + 1)
    # tmux consumes escaped/quoted semicolons itself. Classify every command,
    # including a send-keys after an unrelated first verb.
    expanded = []
    for w, pre, red in ss:
        i = remote_command_start(w)
        if i is not None and os.path.basename(w[i]) == "tmux":
            args = w[i + 1:]
            j = option_end(args, {"-c", "-f", "-L", "-S", "-T"})
            prefix, part = w[:i + 1] + args[:j], []
            for arg in args[j:] + [";"]:
                if arg == ";":
                    if part: expanded.append((prefix + part, pre, red))
                    part = []
                else: part.append(arg)
        else: expanded.append((w, pre, red))
    ss = expanded
    cwds, transport_vars, docker_seen = [], {}, None
    outer_home, perm_home, paren, cd_paren = HOME_OK[0], HOME_OK[0], 0, None
    for k, (w, pre, red) in enumerate(ss):
        paren += pre.count("(") - pre.count(")")
        if cd_paren is not None and paren < cd_paren and isinstance(cwd, Chg): cwd = MOVED      # the subshell with the cd ended
        cwds.append(cwd)
        pcwd = cwds[k - 1] if k else cwd
        i = remote_command_start(w)
        # Assignments count only when a subsequent command position uses their variable.
        assignment_words = w[:i] if i is not None else w
        if i is not None and w[i] in {"export", "declare", "local", "readonly", "typeset"}:
            assignment_words += w[i + 1:]
        for word in assignment_words:
            assignment = re.match(r"([A-Za-z_]\w*)=(.*)$", word, re.S)
            if assignment:
                name, value = assignment.groups()
                transport = FN_TRANSPORT.search(value)
                if transport: transport_vars[name] = transport.group(0); values[name] = value
        if i is not None and w[i] == "read":
            value = " ".join(v for _, v in red)
            transport = FN_TRANSPORT.search(value)
            if transport:
                for name in w[i + 1:]:
                    if re.fullmatch(r"[A-Za-z_]\w*", name): transport_vars[name] = transport.group(0)
        if i is not None:
            for name in re.findall(r"\$\{?([A-Za-z_]\w*)", w[i]):
                if name in transport_vars:
                    REACH[0] = True
                    out.append(("?", "command held in shell variable " + name + " that contains " + transport_vars[name], []))
        prefix_set = [x for x in (w if i is None else w[:i]) if re.match(r"(?:HOME|PWD)\+?=", x)]
        arg_set = [x for x in (w[i + 1:] if i is not None else []) if re.match(r"(?:HOME|PWD)\+?=", x)]
        if (i is None and prefix_set) or arg_set: perm_home = False         # a bare assignment or export HOME=...
        HOME_OK[0] = perm_home and not (i is not None and prefix_set)       # HOME=x cmd: this command only
        for p in env_splits(w, i):
            out += remote_findings(p, cwd, depth + 1)
        if i is None: continue
        b = os.path.basename(w[i])
        if i > 0 and re.search(r"\s", w[i]) and STARTER_LINE.match(w[i]):
            # a wrapper was given a whole command line as one word: watch "ssh host ..."
            out += remote_findings(w[i] + " " + join(w[i + 1:]), cwd, depth + 1)
            continue
        if w[i] != "[" and (w[i] == "{}" or (re.search(r"[$`*?\[]", w[i]) and expand_word(w[i], cwd) is None
                                              and not spelled_program(w[i], own_words(w[i + 1:], pre, red)))):
            out.append(("?", "the command to execute could not be resolved", []))
        if b in ("cd", "pushd", "popd") and cwd is not REMOTE_FILE:
            new = cd_target(b, w[i + 1:], cwd)
            if new is None or piped(pre) or (k + 1 < len(ss) and piped(ss[k + 1][1])):
                cwd = MOVED
            else:
                cwd, cd_paren = Chg(new), paren
            continue
        if b == "sshpass":
            i += 1
            while i < len(w) and w[i].startswith("-"): i += 2 if w[i] in ("-p", "-f", "-d", "-P") else 1
            if i >= len(w): continue
            b = os.path.basename(w[i])
        args = w[i + 1:]
        before = len(out)
        trusted = False
        typed = depth == 0 and not bodies and not red and not piped(pre)
        if b in TRANSPORT_NAMES:
            TRANSPORTS.append(b)
        if b in C_LAUNCH:
            for v in c_values(args):
                out += remote_findings(v, cwd, depth + 1)
        if b in ("ssh", "autossh", "mosh"):
            if b == "mosh":
                j = option_end(args, {"-p", "--port", "--client", "--server", "--ssh",
                                      "--family", "--bind-server", "--predict", "--predict-overwrite"})
                if j == len(args): continue
                host, rest = args[j], args[j + 1:]
                if rest[:1] == ["--"]: rest = rest[1:]
                connection_options = []
                payload = join(rest)               # mosh passes a command and its arguments
            else:
                vals = SSH_VAL | ({"-M"} if b == "autossh" else set())
                host, rest, connection_options = ssh_target(args, vals)
                payload = " ".join(rest)           # ssh itself joins the words with spaces
            if host is None: continue
            got = []
            expansions = set().union(*(getattr(word, "expansions", set()) for word in rest))
            for what, paths in script_dels(payload, depth, outer_expansions=expansions):
                nested = re.search(r" \(on (.*?), through this host\)", what)
                target = nested.group(1) if nested else host
                got.append((target, what, paths))
            trusted = (typed and not heredocs(payload)[1] and trusted_connection(host, connection_options)
                       and HOME_OK[0]
                       and (mosh_plain_options(args[:j]) if b == "mosh" else ssh_plain_options(args, vals)))
            if trusted and got and coarse(payload): got.append((host, coarse(payload), [payload]))
            if got: got.append((host, "the whole remote command, as written", [payload]))
            elif coarse(payload): got.append((host, coarse(payload), [payload]))
            ps = segs(heredocs(payload)[0]) or []
            readers = []
            for pw, _, _ in ps:
                pi = remote_command_start(pw)
                if pi is None: continue
                pb = os.path.basename(pw[pi])
                if shell_reads_stdin(pw) or (INTERP.fullmatch(pb) and interpreter_source(pb, pw[pi + 1:]) is None):
                    readers.append(pb)
            if not payload.strip(): readers.append("sh")
            if readers and b != "mosh":
                for label, t in stdin_texts(ss, k, sc(cwd), sc(pcwd)):
                    if t is None:
                        got.append((host, "a script the guard cannot read is sent to a remote shell (" + ("working directory changed; " if changed(cwd) else "") + label + "); pass a literal file path (no cd before it) or put the commands in the call", []))
                        continue
                    d = []
                    for reader in readers:
                        d += script_dels(t, depth) if reader in SHELL_NAMES else interp_code_dels(reader, t)
                    got += [(host, what + " (in " + label + ")", p) for what, p in d]
                    if d: got.append((host, "the whole script (" + label + ")", [t]))
                    elif any(reader in SHELL_NAMES for reader in readers) and coarse(t): got.append((host, coarse(t) + " (" + label + ")", [t]))
            if got and connection_options:
                got.append((host, "ssh connection options", [" ".join(connection_options)]))
            out += got
        elif b in PSSH_LIKE or re.search(r"(?:^|[-_])ssh$", b):
            TRANSPORTS.append(b)
            host = "the target hosts"
            for n, a in enumerate(args):
                if a in ("-H", "--host") and n + 1 < len(args): host = args[n + 1]; break
                if a in ("-h", "--hosts") and n + 1 < len(args): host = "the hosts listed in " + args[n + 1]; break
            got = [(host, what, paths) for what, paths in payload_scan(args, depth)]
            if b == "prsync":
                dest, src, pos = rsync_dels(args)
                if dest or src: got.append((host, "rsync with a --delete option removes whatever the source does not have (through prsync)", [join(args)]))
            if got: got.append((host, "the whole remote command, as written", [join(args)]))
            out += got
        elif b == "docker":
            if docker_seen is None: docker_seen = docker_line(ss, text)
            hosts, selectors, j, resolved = docker_options(args)
            dh = docker_host(w[:i], hosts, selectors, docker_seen[0][k])
            if dh:
                TRANSPORTS.append("docker")
                verb, rest = (args[j], args[j + 1:]) if j < len(args) else ("", [])
                host = re.sub(r"^ssh://(?:[^@/]*@)?", "", dh).split("/")[0]
                # -H and --context win over DOCKER_HOST: trust only a lone selector, and no other on the line
                trusted = (typed and HOME_OK[0] and trusted_host(dh[6:].split("/")[0]) and not docker_seen[1]
                           and selectors + sum(1 for x in w[:i] if x.startswith(("DOCKER_HOST=", "DOCKER_CONTEXT="))) == 1
                           and not any(heredocs(a)[1] for a in args))
                if not resolved:
                    out.append((host, "the docker command could not be resolved", []))
                elif docker_removes(verb, rest):
                    out.append((host, "docker " + verb + " removes containers, images or volumes there", [join(rest)]))
                elif verb in ("exec", "run"):
                    got = [(host, what, paths) for what, paths in payload_scan(rest, depth)]
                    if trusted and got and coarse(join(rest)): got.append((host, coarse(join(rest)), [join(rest)]))
                    out += got
                    if got: out.append((host, "the whole remote command, as written", [join(rest)]))
        elif b == "curl":
            urls = [a for a in args if re.match(r"(?:sftp|ftps?|scp)://", a, re.I)]
            if urls:
                TRANSPORTS.append("curl")
                host = re.sub(r"^\w+://(?:[^@/]*@)?", "", urls[0]).split("/")[0]
                trusted = typed and HOME_OK[0] and all(url.startswith("sftp://") and trusted_host(
                    re.sub(r"^sftp://", "", url).split("/")[0]) for url in urls)
                for v in curl_quotes(args):
                    m = re.match(r"^\s*[-+*]?\s*(rm|rmdir|dele|rmd|delete)\b\s*(.*)", v, re.I)
                    if m: out.append((host, "sftp " + m.group(1).lower() + " (in curl --quote or --request)", [m.group(2).strip() or v]))
                    elif re.search(r"[$`]", v): out.append((host, "the FTP command could not be resolved", [v]))
        elif b in ("tmux", "screen"):
            if b == "tmux":
                j = option_end(args, {"-c", "-f", "-L", "-S", "-T"})
                if j == len(args): continue
                verb = TMUX_ALIASES.get(args[j], args[j])
                params = args[j + 1:]
                if verb in TMUX_LAUNCH_OPTIONS:
                    launch = params[option_end(params, {"-" + c for c in TMUX_LAUNCH_OPTIONS[verb]}):]
                    if launch:
                        command = launch[0] if len(launch) == 1 or verb == "run-shell" else join(launch)
                        out += remote_findings(command, cwd, depth + 1)
                    continue
                if verb in ("if-shell", "if"):
                    j2 = option_end(params, {"-t"})
                    pos = params[j2:]
                    if pos and not any(re.fullmatch(r"-[A-Za-z]*F[A-Za-z]*", x) for x in params[:j2]):
                        out += remote_findings(pos[0], cwd, depth + 1)
                    for c in pos[1:3]:
                        out += remote_findings("tmux " + c, cwd, depth + 1)
                    continue
                if verb in ("pipe-pane", "pipep"):
                    pos = params[option_end(params, {"-t"}):]
                    if pos: out += remote_findings(pos[0], cwd, depth + 1)
                    continue
                if verb in ("bind-key", "bind", "set-hook", "confirm-before", "confirm"):
                    pos = params[option_end(params, {"-T", "-N", "-t", "-p"}):]
                    if verb in ("bind-key", "bind", "set-hook"): pos = pos[1:]
                    if pos: out += remote_findings("tmux " + (pos[0] if len(pos) == 1 else join(pos)), cwd, depth + 1)
                    continue
                typed = tmux_input(params) if verb == "send-keys" else ""
                if verb == "send-keys" and not typed and re.search(r"[$`]", terminal_target(params, b)):
                    out.append(("?", "tmux target", [terminal_target(params, b)]))
                    out.append(("?", "tmux input could not be resolved", []))
                if typed is None:
                    out.append(("?", "tmux target", [terminal_target(params, b)]))
                    out.append(("?", "the guard cannot decode tmux send-keys hex input (the pane may hold a remote shell)", [join(params)]))
                    continue
            else:
                j = screen_command_start(args)
                if "-X" in args[:j] and args[j:j + 1] in (["screen"], ["exec"]):
                    out += scan_args(args[j + 1:], cwd, depth)
                    continue
                if "-X" in args[:j] and args[j:j + 1] == ["eval"]:
                    for c in args[j + 1:]:
                        out += remote_findings("screen -X " + c, cwd, depth + 1)
                    continue
                if "-X" not in args[:j] and args[j:]:
                    out += remote_findings(join(args[j:]), cwd, depth + 1)
                    continue
                typed = screen_input(args)
            deletes = script_dels(typed, depth + 1)
            if deletes:
                out.append(("?", b + " target", [terminal_target(params if b == "tmux" else args, b)]))
                location = "pane" if b == "tmux" else "window"
                out.append(("?", "the whole " + b + " input (the " + location + " may hold a remote shell)", [typed]))
                out += [("?", what, paths) for what, paths in deletes]
        elif b in ("sftp", "lftp"):
            pos, j, batch = [], 0, []
            while j < len(args):
                if (args[j] == "-b" or (args[j] == "-f" and b == "lftp")) and j + 1 < len(args) and args[j + 1] != "-":     # -b -: the batch is stdin
                    batch.append(("the batch file " + args[j + 1], read_local(args[j + 1], sc(cwd))))
                if b == "sftp" and args[j].startswith("-b") and len(args[j]) > 2:      # -bFILE
                    batch.append(("the batch file " + args[j][2:], read_local(args[j][2:], sc(cwd))))
                if args[j] in ("-c", "-e") and b == "lftp" and j + 1 < len(args): batch.append(("the command text", args[j + 1]))
                if b == "lftp" and args[j][:2] in ("-c", "-e") and len(args[j]) > 2: batch.append(("the command text", args[j][2:]))
                if args[j].startswith("-"): j += opt_width(args[j], SFTP_VAL) if b == "sftp" else (2 if args[j] in ("-c", "-e", "-f", "-u", "-p") else 1)     # sftp -qP 2222
                else: pos.append(args[j]); j += 1
            host = pos[0] if pos else "?"
            context = []
            for label, t in batch + stdin_texts(ss, k, sc(cwd), sc(pcwd)):
                if t is None:
                    out.append((host, b + " commands the guard cannot read (" + label + ")", [])); continue
                context.append(label + ":\n" + t)
                if re.search(r"(?:^|[;\n])\s*[$`\[]", t):
                    out.append((host, "the FTP command could not be resolved", []))
                d, host = ftp_dels(b, host, label, t)
                out += d
                if d: out.append((d[-1][0], "the whole " + b + " command text, as written", ["\n".join(context)]))
        elif b == "rsync":
            dest, src, pos = rsync_dels(args)
            if (dest or src) and any(re.search(r"[$`*?\[]", p) for p in pos):
                out.append(("?", "the rsync delete operands could not be resolved", pos))
            if len(pos) < 2: continue
            remote_end = lambda p: is_remote(p) or p.startswith("rsync://")
            if dest and remote_end(pos[-1]):
                out.append((rsync_host(pos[-1]), "rsync with a --delete option removes whatever the source does not have", [pos[-1]]))
            if src and any(remote_end(p) for p in pos[:-1]):
                rp = [p for p in pos[:-1] if remote_end(p)]
                out.append((rsync_host(rp[0]), "rsync --remove-source-files deletes the transferred files there", rp))
        elif b in ("find", "gfind"):
            for n, a in enumerate(args):
                if a in ("-exec", "-execdir", "-ok", "-okdir"):
                    sub = []
                    for y in args[n + 1:]:
                        if y in (";", "+"): break
                        sub.append(y)
                    out += remote_findings(join(sub), cwd, depth + 1)
        elif b == "fd":
            for n, a in enumerate(args):
                if a in ("-x", "--exec", "-X", "--exec-batch"):
                    sub = args[n + 1:]
                    if ";" in sub: sub = sub[:sub.index(";")]
                    out += remote_findings(join(sub), cwd, depth + 1)
                    break
        elif b == "eval":
            out += remote_findings(" ".join(args), cwd, depth + 1)
        elif b in SHELL_NAMES | {"source", "."}:
            kind, source = shell_input(w[i:])
            fed = any(os.path.basename(x) in ("xargs", "parallel") for x in w[:i])
            if k + 1 < len(ss) and ss[k + 1][1].lstrip().startswith("<("):
                out.append(("?", "a shell runs input from a process substitution that could not be resolved", []))
            if kind == "command":
                out += remote_findings(source, cwd, depth + 1)
            elif kind == "stdin":
                srcs = stdin_texts(ss, k, sc(cwd), sc(pcwd))
                if fed:      # xargs -a list bash: the file is read by xargs, not by the shell
                    for n, a in enumerate(w[:i]):
                        if a in ("-a", "--arg-file") and n + 1 < i: srcs.append(("the file " + w[n + 1], read_local(w[n + 1], sc(cwd))))
                    if not srcs: out.append(("?", "a shell is given names by xargs or parallel that could not be resolved", []))
                for label, t in srcs:
                    if t is None:
                        out.append(("?", "a shell reads input that could not be resolved", [label]))
                    elif fed:      # xargs bash < list: every word is the script the shell is given
                        for name in t.split()[:200]:
                            t2 = read_local(name, cwd)
                            if t2: LOCAL_SCRIPT_FINDINGS.extend(local_script_findings(t2))
                    elif t:
                        if label.startswith("the file "): LOCAL_SCRIPT_FINDINGS.extend(local_script_findings(t))
                        else: out += remote_findings(t, cwd, depth + 1)
            elif kind == "file" and cwd is not REMOTE_FILE:
                t = read_local(source, cwd)
                if t: LOCAL_SCRIPT_FINDINGS.extend(local_script_findings(t))
        elif "/" in w[i] and cwd is not REMOTE_FILE:
            t = local_executable(w[i], cwd)
            if t: LOCAL_SCRIPT_FINDINGS.extend(local_script_findings(t))
        if b not in HANDLED and b not in DATA_CMDS:
            out += scan_args(args, cwd, depth)
        if trusted:
            out[before:] = trusted_findings(out[before:])
        for row in out[before:]:
            FINDING_TOOLS.setdefault(finding_key(row), b if b in TOOL_NAMES else "")
    HOME_OK[0] = outer_home
    if values and re.search(r"\$\(|`", code): AGAIN[0] = True
    for sub in live_subs(code) if SECOND[0] else []:      # last, so that OUT=$($SSH ...) is read with what SSH holds
        for name, value in values.items():
            sub = re.sub(r"\$(?:\{" + name + r"\}|" + name + r"\b)", lambda m: value, sub)
        out += remote_findings(sub, start_cwd, depth + 1)
    return out


def clean(s, cap):
    s = str(s).strip().replace("\r", "").replace("\t", "\\t").replace("\n", "\\n")      # one line, spaces as written
    return s if len(s) <= cap else s[:cap] + " [CUT: " + str(len(s) - cap) + " more characters not shown, so this list is INCOMPLETE; read the command itself]"


# What the guard could not read is worth a question unless it is certain that no delete is spelled: in the call, or in a
# file the call names. The search is lexical, quotes and escapes aside, and knows more words than the parser: a word too
# many keeps a question, and so does a file the call feeds or runs that is not found, not readable or too large. What
# runs on the host (a script stored there, a shell there on input the guard cannot read) needs, besides, a call without
# a word that can write or download a file and without a redirection.
UNREAD = re.compile(r"the filter script could|the command to execute could|a shell (?:function|alias) is defined|command held in shell variable"
                    r"|a shell runs input|a shell is given names|a shell reads input|the guard cannot decode tmux|tmux input could not")
STORED = "the guard cannot read a script stored on the remote host"
SPELL_PAIRS = [(r"(?i)docker|compose|podman", r"(?i)(?<![a-z0-9])down(?![a-z0-9])"), (r"(?i)(?<![a-z0-9])zip(?![a-z0-9])", r"(?<![\w-])-\w*m")]
WRITES = re.compile(r"(?i)>|(?<![a-z0-9])(?:tee|cp|mv|ln|dd|ed|ex|vim?|nano|sed|awk|install|touch|split|patch|make|tar|unzip|zip|7z|jar|cpio|git|svn|hg"
                    r"|curl|wget|aria2c|fetch|ftp|sftp|scp|pscp|pdcp|prsync|rsync|rclone|gcloud|lftp|nc|npm|npx|yarn|pnpm|pip3?|pipx|uv|poetry|gem|bundle|cargo|go|composer|just|rake|cap|fly|flyctl|glab|zstd|unzstd|bunzip2?|apt|apt-get|dpkg|rpm|yum|dnf|apk"
                    r"|brew|snap|docker|podman|kubectl|helm|ansible|puppet|salt|chef|terraform|base64|openssl|aws|gsutil|az|gh)(?![a-z0-9])|<<|(?:python[\d.]*|perl|ruby|node|php)\s+-|\bopen\(|write|download|upload|(?:g|bz|x|z)(?:un)?zip|unxz")
FILTERS = {"sed", "gsed", "awk", "gawk", "grep", "egrep", "fgrep", "rg", "jq", "yq", "perl", "tr", "cut"}      # the first operand is a program
READS = {"cat", "tac", "head", "tail", "nl", "envsubst", "gunzip", "zcat", "base64", "m4", "sort", "uniq"} | FILTERS
SHOWS = READS | {"wc", "less", "more", "column", "fold", "tee", "diff", "read", "echo", "printf", "while", "done", "do"}
FILE_LIMIT = 1 << 18


def fed_names(text, depth=0):
    """The local files that are fed to something or run, as written: < FILE, cat FILE | ..., bash FILE, source FILE, ./FILE."""
    code, bodies = heredocs(text)
    names = [n for n in re.findall(r"(?<![<&])<(?![<(&=])[ \t]*([^\s;&|()<>]+)(?!>)(?=[\s;&|()<>]|$)", code) if not n.isdigit() and n != "/dev/null"] if depth == 0 else []
    cmds = segs(code, bodies)
    if cmds is None or depth > 3: return names + ["$"]
    for sub in live_subs(code): names += fed_names(sub, depth + 1)
    for k, (w, pre, red) in enumerate(cmds):
        while w and (w[0] in {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "time", "sudo", "nohup", "exec", "command"} or re.match(r"[A-Za-z_]\w*=", w[0])): w = w[1:]
        if not w: continue
        name, args = os.path.basename(w[0]), [a for a in w[1:] if not re.match(r"-|\d+$", a)]
        rest = []
        for x, p, _ in cmds[k + 1:]:
            if p not in ("|", "|&"): break
            rest.append(os.path.basename(x[0]) if x else "")
        if name in READS and (depth or pre.endswith("(") or rest and not SHOWS.issuperset(rest)): names += args[1:] if name in FILTERS else args
        elif name in SHELL_NAMES and any(re.match(r"-\w*c$", a) for a in w[1:]): names += fed_names(" ".join(args), depth + 1)
        elif name == "eval": names += fed_names(" ".join(args), depth + 1)
        elif name in SHELL_NAMES | {"source", "."}: names += args[:1]
        elif name in {"xargs", "parallel"} and "-a" in w[:-1]: names.append(w[w.index("-a") + 1])
        elif "/" in w[0] and "$" not in w[0] and "`" not in w[0]: names.append(w[0])
    return names


def raw_texts():
    """The call, as typed and with its $'...' words decoded, and the files it names, or None where a file that is fed or
    run cannot be read for certain. No path is worked out beyond a plain word in the directory of the call or in one a
    plain cd names: anything else about such a file counts as not found."""
    import glob
    text = ORIG
    for name, value in re.findall(r"(?<![\w$])([A-Za-z_]\w*)=[\"\x27]?([^\s;&|()\"\x27$`]+)", ORIG)[:50]:
        text = re.sub(r"\$(?:\{" + name + r"\}|" + name + r"(?!\w))", lambda m: value, text)
    texts, bases, size, lost = [ORIG, ansi_c(ORIG), text], [os.environ.get("RD_CWD") or "."], 0, False
    for where in re.findall(r"(?<![\w-])(?:cd|pushd|popd)(?![\w-])[ \t]*([^;&|()\n]*)", ORIG):
        to = [os.path.join(b, os.path.expanduser(where.strip())) for b in bases]
        if not where.strip() or len(bases) > 20 or not any(map(os.path.isdir, to)): lost = True      # where the call goes is not known
        else: bases += [d for d in to if os.path.isdir(d)]
    paths = lambda word: {os.path.join(b, os.path.expanduser(word)) for b in bases}
    words = re.split(r"[\s;&|<>()\"\x27`=,]+", ORIG + " " + text)
    words += [a or b or c for a, b, c in re.findall(r"\x27([^\x27]+)\x27|\x22([^\x22]+)\x22|((?:\\.|[^\s;&|<>()\x22\x27`])+)", text)]
    words += [w[2:] if w[0] == "-" else w[1:] for w in words if w[:1] in ("-", "@")]
    words = [re.sub(r"^(?:\$HOME|\$\{HOME\})(?=/)", "~", re.sub(r"^(?:\$PWD|\$\{PWD\})/", "", w.replace("\\", ""))) for w in words]
    fed = [re.sub(r"^([\x27\"])([^\x27\"]*)\1$", r"\2", n) for n in fed_names(ORIG)]
    for n in fed:
        if re.search(r"[$`*?\[\\\x27\"]", n) or lost and not re.match(r"[/~]", n) or not any(map(os.path.isfile, paths(n))): return None
    for word in dict.fromkeys(fed + words):
        if not word or word[0] in "-$": continue
        for path in paths(word):
            found = glob.glob(path) if re.search(r"[*?\[]", path) else [path]
            if len(found) > 50: return None
            for p in found:
                try:
                    if not os.path.isfile(p): continue
                    with open(p, "rb") as f: body = f.read(FILE_LIMIT + 1)
                except OSError: return None
                if b"\0" in body[:1024]: continue      # a program
                size += len(body)
                if len(body) > FILE_LIMIT or size > 4 * FILE_LIMIT: return None
                texts.append(body.decode(errors="replace"))
    return texts


CLIENTS = r"(?:(?<![\w.-])|(?<=:-))(?:auto)?(?:ssh|mosh|sftp|lftp|ftp|scp|rsync|tmux|screen|parallel-ssh|pssh|pscp|prsync|pdsh|pdcp|clush)(?![\w./-])"
QUIET = re.compile(r"\d?>&\d|(?:\d|&)?>\s*/dev/null(?![\w/.])")


def helpers(text):
    """The text of every function or alias defined here and of every call of one, or None where that cannot be told."""
    names, spans, defs = [], [], list(re.finditer(r"([A-Za-z_][\w.-]*)\s*\(\s*\)\s*(?=[{(])", text))
    if len(defs) != len(re.findall(r"\(\s*\)", text)) or re.search(r"(?<![\w-])function\s", text): return None
    for m in defs:
        depth = 0
        for t in re.finditer(r"\$\{[^{}]*\}|\\.|\x27[^\x27]*\x27|\x22(?:\\.|[^\x22\\])*\x22|[{}()]", text[m.end():]):
            depth += {"{": 1, "(": 1, "}": -1, ")": -1}.get(t.group(), 0)
            if depth == 0 and t.group() in ("}", ")"): break
        else: return None
        names.append(m[1]); spans.append(text[m.start():m.end() + t.end()])
    for m in re.finditer(r"(?<![\w-])alias\s+([\w.-]+)=[^;&|\n]*", text): names.append(m[1]); spans.append(m.group())
    if set(names) & (SHOWS | SHELL_NAMES | {"cd", "test", "git", "docker"}): return None      # the reading below takes these for the tools
    called = re.compile(r"(?<![\w./-])(?:" + "|".join(map(re.escape, names)) + r")(?![\w-])[^;&|\n]*") if names else None
    return spans + called.findall(text) if names else None


def carries(text, client):
    """Whether this call could send something nobody has read: any input, pipe, here-document, word that writes or
    downloads, glob or expansion, but for the variables that hold the client itself."""
    for name in {m[1] for m in re.finditer(r"([A-Za-z_]\w*)=(\x22[^\x22$`]*\x22|\x27[^\x27]*\x27|[^\s;&|()$`\x22\x27]*)", text) if client.search(m[2])}:
        if len(re.findall(r"(?<!\w)" + name + r"(?!\w)(?!\})", re.sub(r"\$" + name + r"(?!\w)", "", text))) == 1:      # set once, and by nothing else
            text = re.sub(r"\$(?:\{" + name + r"\}|" + name + r"(?!\w))", "", text)
    text = QUIET.sub("", text)
    return bool(re.search(r"[$`<]|(?<!\|)\|(?!\|)|[*?]|\[[^\s\]]|\{[^\s{}]*[,.]", text) or WRITES.search(text))


def worth_asking(rows, again=False, first=True):
    """The findings that stay. AGAIN: this is the second reading. FIRST: the first one had findings of its own."""
    on_host = lambda r: r[0] != "?" or r[1].endswith("through this host)")
    stored = lambda r: r[1].startswith(STORED) or on_host(r) and r[1].startswith("a shell r")
    if not any(UNREAD.match(r[1]) or stored(r) for r in rows): return rows
    texts = raw_texts()
    if texts is None: return rows
    # r""m, r\m and 'r\x6d' spell rm, and so do 'ls\nrm x' and -c"rm x": read once without quotes and escapes, once with spaces there.
    text = re.sub(r"\\(?:x([0-9a-fA-F]{1,2})|[uU]([0-9a-fA-F]{4})|([0-7]{1,3}))", lambda m: chr(int(m[1] or m[2], 16) if m[1] or m[2] else int(m[3], 8)), "\n".join(texts))
    raw = re.sub(r"\\\n|[\x27\"\\]", "", text) + "\n" + re.sub(r"\\.|[\x27\"]", " ", text)
    if SPELLS.search(raw) or any(re.search(a, raw) and re.search(b, raw) for a, b in SPELL_PAIRS): return rows
    writes = WRITES.search(QUIET.sub("", raw))
    # A function, an alias or a client in a variable ends the reading of what it sends, so nothing else says that this
    # was not read. Dropped only where there is nothing to read. A helper that no client is near is no such case: the
    # second reading goes past it.
    client = re.compile(CLIENTS + (r"|docker|podman" if re.search(r"ssh://|DOCKER_(?:HOST|CONTEXT)", ORIG) else ""))
    held = [m.group() for m in re.finditer(r"(?<![\w-])(?:[A-Za-z_]\w*(?:\[[^\]]*\])?\+?=(?:\$?\([^)]*|\x22[^\x22]*|\x27[^\x27]*|`[^`]*|[^\s;&|]*)|for\s+\w+\s+in\s[^;\n]*|(?:read|mapfile|readarray)\s.*<<(?s:.*))", ORIG)]
    unsure = carries(ORIG, client)
    # $(tmux ls) and $(ssh host ...) hold what a client prints; $(command -v ssh) and $(echo ssh host) hold the client
    printed = re.compile(r"(\$\(|`|[;&|])\s*(?:" + client.pattern + r")")
    near = any(client.search(printed.sub(r"\1", h) if re.search(r"\$\(|`", h) else h) for h in held)
    parts = helpers(ORIG)
    apart = not again and parts is not None and not any(map(client.search, parts)) and not (near and any("$" in p for p in parts))

    def folder(name):
        """NAME holds one plain path that only passes through a folder named like a client, and no use of it ends in one."""
        values = re.findall(r"(?<!\w)" + name + r"\+?=(\S*?)(?=[\s;&|)]|$)", ORIG)
        return len(values) == 1 and bool(re.fullmatch(r"[\w.~/-]+", values[0])) and not client.search(values[0]) and not re.search(r"\$\{?" + name + r"\}?[\x27\"]?/(?:[\w.-]+/)*(?:" + client.pattern + ")", ORIG)

    def keep(r):
        if stored(r): return writes or re.search(r"[$`]", " ".join(r[2]))
        if not UNREAD.match(r[1]): return True
        if again and not first: return False
        if r[1].startswith("a shell function") or r[1].startswith("a shell alias"): return unsure and (on_host(r) or not apart)
        if r[1].startswith("command held in"): return unsure and not folder(r[1].split()[5])
        return unsure and near and r[1].startswith("the command to execute")
    kept = [r for r in rows if keep(r)]
    return kept if any(not r[1].startswith("the whole") and r[1] not in {"tmux target", "screen target", "ssh connection options"} for r in kept) else []


# The first reading stops at a function or alias and reads a substitution before the variables around it are known. Where
# it finds nothing, a second one goes on past the first and reads the substitutions last.
SECOND, AGAIN = [False], [False]
remote = []
if REMOTE or os.environ.get("RD_PROBE") == "1":
    try:
        cwd = os.environ.get("RD_CWD", "")
        # A file hit only schedules analysis. It must not turn uncertainty in a
        # transport-free typed command into an ask about a local script.
        if not REMOTE and not files_hit(ORIG, cwd): NEW_ONLY[0] = True
        for SECOND[0] in (False, True):
            if REMOTE or files_hit(ORIG, cwd):
                remote = remote_findings(ORIG, cwd)
            # Typed uncertainty requires a typed transport. Local script findings
            # are independent and contain only lexical floor matches.
            if not (TRANSPORTS or REACH[0]): remote = []
            if not SECOND[0]: first = bool(remote)
            remote = worth_asking(remote, SECOND[0], first)
            if remote or LOCAL_SCRIPT_FINDINGS or not AGAIN[0]: break
        remote += LOCAL_SCRIPT_FINDINGS
        REMOTE = bool(remote)
    except Exception:
        # The transport gate already fired. Any parser failure must ask.
        sys.exit(3)
seen, rows = set(), []
remote.sort(key=lambda x: not x[1].startswith("the whole"))      # the text as written first
if len(remote) > 40:      # the list is cut below: what names a delete must not be what is lost
    remote.sort(key=lambda x: x[1].startswith("the whole") or not (deletion(x) or re.search(r"\b(?:rm|rmdir|unlink|shred|srm)\b|delet|remov", x[1])))
for host, what, paths in remote:
    row = "R\t" + clean(host, 120) + "\t" + clean(what, 300) + "\t" + clean(" ".join(paths), 3000)
    if row not in seen:
        seen.add(row); rows.append(row)
if len(rows) > 40:
    rows = rows[:40] + ["R\t?\t" + str(len(rows) - 40) + " more findings not shown, so this list is INCOMPLETE; read the command and any script it sends\t"]
for row in rows:
    print(row)
facts = [r for r in remote if not r[1].startswith("the whole") and r[1] not in {"tmux target", "screen target"}]
facts.sort(key=lambda r: not deletion(r))
if facts:
    tool = FINDING_TOOLS.get(finding_key(facts[0]), "")
    if tool: print("T\t" + tool)
elif TRANSPORTS: print("T\t" + TRANSPORTS[0])
if LOCAL:
    r = reasons(ORIG)
    if r:
        print("L\t" + clean(r, 400))
print("CHECKED")
PY
  _RD_PY=$(cat <&3)
  exec 3<&-
  fi
  _RD_RC=0
  _RD_OUT=$(printf '%s' "$COMMAND" | RD_LOCAL=$_RD_LOCAL RD_REMOTE=$_RD_REMOTE RD_PROBE=$_RD_PROBE RD_FILEHIT=$_RD_FILEHIT RD_NEW=$_RD_NEW RD_CWD="$_TRASH_CWD" python3 -c "$_RD_PY" 2>/dev/null) || _RD_RC=$?
  # A failed parser still gets the local lexical floor before the typed fallback.
  if [ "$_RD_RC" != 0 ] || [[ $_RD_OUT != *CHECKED ]]; then _rd_script_floor; fi
  if { [ "$_RD_RC" != 0 ] || [[ $_RD_OUT != *CHECKED ]]; } && [ "$_RD_REMOTE" = 1 ] && [ "$_RD_FILEHIT" = 0 ]; then
    _rd_remote_ask "?"$'\t'"parser unavailable; analysis INCOMPLETE" "failed"
  fi
  _RD=""; _RD_R=""; _RD_TOOL=""
  while IFS= read -r _rd_line; do
    case "$_rd_line" in
      T$'\t'*) _RD_TOOL=${_rd_line#T$'\t'} ;;
      L$'\t'*) [ -z "$_RD" ] && _RD=${_rd_line#L$'\t'} ;;
      R$'\t'*) _RD_R+="${_rd_line#R$'\t'}"$'\n' ;;
    esac
  done <<< "$_RD_OUT"
  if [ -z "$_RD" ] && [ -n "$_RD_R" ]; then
    _rd_remote_ask "$_RD_R"
  fi
  if [ -n "$_RD" ]; then
    # The local check reads the whole command and cannot tell a remote delete from a local one in
    # this form (a shell or interpreter word outside the quotes, an unquoted remote command), so it
    # stays a block, exactly as before the remote rule existed.
    [ -n "$_RD_R" ] && echo "Note: this command also deletes on a remote host, and in this form the local check cannot tell the two apart. A remote delete goes to the user's prompt when it is a plain rm or find in a single-quoted ssh command of its own (ssh HOST 'rm -- PATH'; ssh HOST 'find DIR ... -exec rm {} +'), with nothing local in the same call." >&2
    echo "Blocked: a real delete that skips the Trash: $_RD." >&2
    echo "Use rm on the command line itself (with rmtrash installed it goes to the Trash and is recorded for review), or call ~/.megavibe/scripts/trash.sh from the code. A glob or rmtree over a scratch directory has destroyed finished work for good before." >&2
    echo "If this is only text (a commit message, a note), run it as its own Bash call, or write it to a file with the Write tool and pass the file (git commit -F, gh pr create --body-file). If a human has decided the delete must be unrecoverable, they set MEGAVIBE_ALLOW_REAL_DELETE=1 in Claude Code's environment." >&2
    exit 2
  fi
fi

exit 0
