#!/bin/bash
# env-dump-guard.sh: keep the shell environment out of tool results.
#
# A tool result goes to the model provider and into the session transcript. A
# Claude Code session inherits the environment of the shell that started it, so
# a command that prints that environment sends every secret in it. These forms
# print the whole environment: a bare `env`, `env NAME=` with no command after
# it, `printenv`, `export`, `export -p`, `set`, `declare -p` and `declare -x`.
#
# Registered twice, for Bash only:
#   PreToolUse:  refuses (exit 2) a command where one of those runs with its output
#                going to the tool result or into a pipe, i.e. not redirected to a file.
#                `env > file`, `printenv HOME`, `env A=1 cmd`
#                and `env -i` all pass, and so does a group whose output is
#                redirected (`(env) > f`, `{ env; } > f`,
#                `if ...; then env; fi > f`). Heredoc bodies and quoted text are data,
#                not commands, and are not inspected.
#   PostToolUse and PostToolUseFailure (a command that exits non-zero is a
#                failed call, and its output still went out):
#                when a result still looks like an environment dump (many
#                NAME=value lines including PATH/HOME/SHELL/USER/PWD), tells the
#                session and the user at once, by variable NAME only (never a
#                value), which credential-looking variables went out, in the
#                same turn.
#
# A dump passes only when its output goes to a file. Any pipe is refused, whatever
# follows it: a name filter such as `cut -d= -f1` passes the continuation lines of a
# value that spans lines, and a counting tool can have an option that echoes its input.
# Reading one named variable (`printenv HOME`, `$HOME`) is not a dump.
#
# Known gaps, accepted: the dump command inside `bash -c '...'`, `eval`, `$(...)`
# or a script file; `ps eww`, /proc/*/environ. The PostToolUse check is the net
# for these.
#
# Runs in every project (a dump is not project-specific), like
# block-dangerous-bash.sh. Without python3 it does nothing. Parse failures pass.
#
# Off switch: set "MEGAVIBE_ENV_DUMP_GUARD": "0" in the env block of your own
# ~/.claude/settings.json. Both checks are then off. The hook cannot tell a variable
# exported before launch from one Claude Code injected from a project's
# .claude/settings*.json, which a cloned repository controls, so the process value
# alone never counts: it must be exactly 0 AND the user-level settings file (found
# through $HOME, the same trust boundary as scripts/memory-config.sh) must set it to
# exactly "0". A value set inside the guarded command never counts. Anything unclear
# (file missing, not a regular file, unreadable, too large, unparseable) keeps the
# guard on.
if [ "${MEGAVIBE_ENV_DUMP_GUARD-}" = "0" ] && [ -n "${HOME-}" ] && command -v python3 >/dev/null 2>&1; then
  if python3 -I -c '
import json, os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 1048576:
            sys.exit(1)
        raw = os.read(fd, 1048577)
    finally:
        os.close(fd)
    data = json.loads(raw.decode("utf-8-sig"))
except Exception:
    sys.exit(1)
env = data.get("env") if isinstance(data, dict) else None
sys.exit(0 if isinstance(env, dict) and env.get("MEGAVIBE_ENV_DUMP_GUARD") == "0" else 1)' "$HOME/.claude/settings.json" 2>/dev/null; then
    cat >/dev/null 2>&1
    exit 0
  fi
fi
command -v python3 >/dev/null 2>&1 || exit 0

# Cheap prefilter in bash, so python starts only when there is something to look at.
INPUT=$(cat)
if [[ $INPUT == *'"PostToolUse"'* || $INPUT == *'"PostToolUseFailure"'* ]]; then
  [[ $INPUT == *PATH=* || $INPUT == *HOME=* ]] || exit 0
else
  # \n and \t: the JSON escapes of a newline or tab before the word
  _re='(^|[^A-Za-z0-9_]|\\[nt])(env|printenv|export|set|declare|typeset)([^A-Za-z0-9_]|$)'
  [[ $INPUT =~ $_re ]] || exit 0
fi

exec python3 -I -c '
import json, re, shlex, sys

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(data, dict) or data.get("tool_name") != "Bash":
    sys.exit(0)
event = data.get("hook_event_name", "")

NAME = r"[A-Za-z_][A-Za-z0-9_]*"
ASSIGN = re.compile(r"^" + NAME + r"=")
# The same name rule as redact-secrets.sh.
SECRETISH = re.compile(r"(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|PWD|PW|CREDENTIAL|AUTH|PAT|APIKEY)(?:_|$)", re.I)
SECRETISH2 = re.compile(r"(?:PASSWORD|PASSWD|SECRET|TOKEN|APIKEY|CREDENTIAL)", re.I)

def strip_heredocs(text):
    """Drop heredoc bodies: they are data for the command, not shell."""
    lines = text.split("\n")
    out, pending, i = [], [], 0
    opener = re.compile(r"<<(-?)[ \t]*(?:\x27([^\x27\n]+)\x27|\"([^\"\n]+)\"|([^\s;|&<>()\x27\"]+))")
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        found = [(m.group(1) == "-", m.group(2) or m.group(3) or m.group(4).replace("\\", ""))
                 for m in opener.finditer(line) if not line[m.start():].startswith("<<<")]
        for dash, word in found:
            # a heredoc only when a later line closes it
            j = i
            while j < len(lines) and (lines[j].lstrip("\t") if dash else lines[j]) != word:
                j += 1
            if j < len(lines):
                i = j + 1
    return "\n".join(out)

SEPS = {";", ";;", ";&", ";;&", "&", "&&", "||", "|", "|&", "(", ")", "\n"}
OPS = [";;&", "&>>", ";;", ";&", "&&", "||", "|&", "&>", ">>", ">|", ">&", "<<", "<&", "<>",
       "<", ">", "(", ")", ";", "&", "|"]
SKIP = {"if", "then", "else", "elif", "fi", "do", "done", "while", "until", "in",
        "esac", "!", "{", "}", "time", "command", "builtin", "exec", "nohup", "nice", "sudo", "doas"}

def segments(cmd):
    text = strip_heredocs(cmd).replace("\\\n", " ")     # a backslash-newline continues the line
    # each newline ends a command; the separator goes AFTER the newline, because a
    # comment runs to the end of its line and would swallow a separator placed before it
    lx = shlex.shlex(text.replace("\n", "\n ; "), posix=True, punctuation_chars=True)
    lx.whitespace_split = True
    toks = []
    for t in lx:                 # shlex fuses adjacent operators: ");" or ")>" is one token
        if t and all(c in "();<>|&" for c in t):
            while t:
                op = next(o for o in OPS if t.startswith(o))
                toks.append(op)
                t = t[len(op):]
        else:
            toks.append(t)
    seg, out = [], []
    for t in toks:
        if t in SEPS:
            out.append((seg, t))
            seg = []
        else:
            seg.append(t)
    out.append((seg, ""))
    return out

def dest(seg):
    # Where stdout and stderr end up after every redirection, in order: "OUT"/"ERR" for the
    # descriptors the command inherited (both reach the tool result), "FILE" for a file,
    # "DEV" for a terminal or descriptor path or a descriptor we cannot follow.
    out, err = "OUT", "ERR"
    for k, t in enumerate(seg):
        if t not in (">", ">>", ">|", "&>", "&>>", ">&"):
            continue
        prev = seg[k - 1] if k else ""
        fd = int(prev) if prev.isdigit() else 1
        tgt = seg[k + 1] if k + 1 < len(seg) else ""
        here = "DEV" if is_dev(tgt) else "FILE"
        if t in ("&>", "&>>"):
            out = err = here
            continue
        if t == ">&":
            if tgt == "1":
                val = out
            elif tgt == "2":
                val = err
            elif tgt == "-":
                val = "FILE"               # closed: nothing is written
            elif tgt.isdigit():
                val = "DEV"
            else:
                if fd == 1:                # >& file: stdout and stderr to the file
                    out = err = here
                continue
        else:
            val = here
        if fd == 1:
            out = val
        elif fd == 2:
            err = val
    return out, err

def stdout_redirected(seg):
    # stdout ends in a file (env > f, env &> f, env 2>/dev/null >&2); not env 3> f or env > f >&2
    return dest(seg)[0] == "FILE"

OPEN_W = {"{", "if", "while", "until", "for", "case", "select"}
CLOSE_W = {"}", "fi", "done", "esac"}

def after_close(rest, sep, nxt=None):
    # what follows a closing ")", "}", "fi", "done" or "esac". True: the output of the
    # group goes to a file. False: it goes into a pipe, to stderr or to a terminal, which
    # reach the tool result whatever encloses them. None: undecided.
    o = dest(rest)[0]
    if o in ("ERR", "DEV"):
        return False
    if o == "FILE":
        return True
    if not words(rest) and sep in ("|", "|&"):
        return False
    return None

def group_redirected(segs, i):
    # (env) > f, { env; } > f, if ...; then env; fi > f: the output of the group
    # that holds the dump goes elsewhere. Walk forward from segment i and look
    # at what follows each closer of a group the dump sits in.
    depth = 0
    for j in range(i, len(segs)):
        seg, sep = segs[j]
        toks = seg if j > i else []
        for k, t in enumerate(toks):
            lead = k == 0 or toks[k - 1] in SKIP or toks[k - 1] in CLOSE_W
            if lead and t in OPEN_W:
                depth += 1
            elif lead and t in CLOSE_W:
                depth -= 1
                if depth < 0:
                    r = after_close(toks[k + 1:], sep, segs[j + 1][0] if j + 1 < len(segs) else None)
                    if r is not None:
                        return r
                    depth = 0
        if sep == "(":
            depth += 1
        elif sep == ")":
            depth -= 1
            if depth < 0:
                nseg, nsep = segs[j + 1] if j + 1 < len(segs) else ([], "")
                lead = []
                for t in nseg:
                    if t in CLOSE_W or (t and t[0] not in "<>&" and not t.isdigit() and not lead):
                        break
                    lead.append(t)
                r = after_close(lead if lead else nseg, nsep, segs[j + 2][0] if j + 2 < len(segs) else None)
                if r is not None:
                    return r
                depth = 0
    return False

def words(seg):
    # drop redirections and their targets
    w, skip = [], False
    for k, t in enumerate(seg):
        if skip:
            skip = False
            continue
        if t and t[0] in "<>&":
            skip = True
            continue
        if t.isdigit() and k + 1 < len(seg) and seg[k + 1][:1] in "<>":
            continue                 # the fd number of a redirection (2>/dev/null)
        w.append(t)
    return w

def dumps(w):
    k = 0
    while k < len(w):
        if w[k] == "command":
            # command -p env, command -- env run env; command -v/-V only look the name up
            k += 1
            while k < len(w) and w[k].startswith("-") and w[k] != "-":
                if w[k] == "--":
                    k += 1
                    break
                if "v" in w[k] or "V" in w[k]:
                    return None
                k += 1
            continue
        if w[k] in SKIP or ASSIGN.match(w[k]):
            k += 1
            continue
        break
    if k >= len(w):
        return None
    cmd, args = w[k].rsplit("/", 1)[-1], w[k + 1:]
    if cmd == "env":
        a = 0
        while a < len(args):
            x = args[a]
            if x in ("-i", "-", "--ignore-environment") or x.startswith("-i"):
                return None          # an emptied environment prints only what it is given
            if x in ("--help", "--version"):
                return None          # prints usage or version, not the environment
            if x in ("-S", "--split-string") or x.startswith("--split-string=") or (x.startswith("-S") and len(x) > 2):
                # env -S "STRING": the string is split into the command (and assignments) to run
                if x in ("-S", "--split-string"):
                    text, rest = (args[a + 1] if a + 1 < len(args) else ""), args[a + 2:]
                else:
                    text, rest = (x.split("=", 1)[1] if x.startswith("--") else x[2:]), args[a + 1:]
                try:
                    return dumps(["env"] + shlex.split(text) + rest)
                except ValueError:
                    return None
            if x in ("-u", "-C", "-P", "--unset", "--chdir"):
                a += 2
                continue
            if x.startswith("-") or ASSIGN.match(x):
                a += 1
                continue
            return dumps(args[a:])   # env runs the rest: a dump only if the rest is one
        return "env" + ("" if not args else " " + " ".join(args[:3]))
    if cmd == "printenv":
        if any(not x.startswith("-") or x in ("--help", "--version") for x in args):
            return None              # one named variable, or usage or version
        return "printenv"
    if cmd == "export":
        return "export" if all(x in ("-p", "--") for x in args) else None
    if cmd in ("declare", "typeset"):
        flags = "".join(x[1:] for x in args if x.startswith("-"))
        if any(not x.startswith("-") for x in args) or "f" in flags.lower():
            return None
        return cmd + ("" if not args else " " + " ".join(args))
    if cmd == "set":
        return "set" if not args else None
    return None

DEVS = {"/dev/stderr", "/dev/stdout", "/dev/tty", "/dev/fd/1", "/dev/fd/2"}

def is_dev(t):
    # a path that is a descriptor or the terminal, not a file: output there is not redirected away
    return t in DEVS or t.startswith("/dev/fd/") or (t.startswith("/proc/") and "/fd/" in t)

def safe_output(segs, i):
    # the dump in segment i passes only when its output goes to a file (env > f), or the
    # group holding it does ((env) > f). A pipe is refused whatever follows it: no later
    # stage is trusted to drop the values (a filter passes the continuation lines of a
    # value that spans lines, and an option can echo its input).
    seg, sep = segs[i]
    o = dest(seg)[0]
    if o == "FILE":
        return True
    if o in ("ERR", "DEV") or sep in ("|", "|&"):
        return False
    return group_redirected(segs, i)

def pre():
    cmd = (data.get("tool_input") or {}).get("command")
    if not isinstance(cmd, str) or not re.search(r"\b(env|printenv|export|set|declare|typeset)\b", cmd):
        return
    try:
        segs = segments(cmd)
    except Exception:
        return
    # A case pattern is not a command: after `case WORD in` or `;;`, every segment up to
    # the one closed by ")" is a pattern, `a|b)` alternatives included; `esac` ends it.
    case_arm = False
    for i, (seg, sep) in enumerate(segs):
        w = words(seg)
        if case_arm:
            if w and w[0] == "esac":
                case_arm = False
            else:
                if sep == ")":
                    case_arm = False
                continue
        if w and w[0] == "case":
            case_arm = w[-1] == "in" or sep == "|"
            continue
        if sep in (";;", ";&", ";;&"):
            case_arm = True
        hit = dumps(w)
        if hit and not safe_output(segs, i):
            sys.stderr.write(
                "[megavibe env-dump-guard] Blocked: `%s` prints the whole environment, secrets included, into the "
                "tool result. Write it to a file instead (`env > file`); a pipe is refused whatever follows it.\n"
                "Names only: `awk \x27BEGIN{for (k in ENVIRON) print k}\x27`. Is NAME set: `[ -n \"${NAME+x}\" ] && echo set`. "
                "One non-secret value: `printenv NAME`.\n" % hit)
            sys.exit(2)

def post():
    resp = data.get("tool_response")
    if resp is None:
        resp = data.get("error")         # PostToolUseFailure: a failed call carries its output here
    if isinstance(resp, dict):
        text = "\n".join(str(resp.get(k) or "") for k in ("stdout", "stderr", "output"))
    else:
        text = str(resp or "")
    text = text.replace("\0", "\n")    # env -0 / printenv -0 separate with NUL
    pat = re.compile(r"^(?:declare -[a-zA-Z]+ |typeset -[a-zA-Z]+ |export |setenv )?(" + NAME + r")=", re.M)
    names = []
    for m in pat.finditer(text):
        if m.group(1) not in names:
            names.append(m.group(1))
    core = {"PATH", "HOME", "SHELL", "USER", "PWD", "LOGNAME", "TMPDIR"}
    if len(names) < 12 or len(core.intersection(names)) < 2:
        return
    secret = [n for n in names if SECRETISH.search(n) or SECRETISH2.search(n)]
    if not secret:
        return
    shown = " ".join(secret[:60]) + ("" if len(secret) <= 60 else " (+%d more)" % (len(secret) - 60))
    msg = ("[megavibe env-dump-guard] This Bash result contains an environment dump (%d variables) and has "
           "already been sent to the model provider. %d variable names look like credentials: %s. "
           "Tell the user now, in your next sentence, which credentials went out so they can replace them; "
           "do not repeat any value, and do not print the environment again." % (len(names), len(secret), shown))
    print(json.dumps({"systemMessage": "Environment dump in a tool result; credential-like variables in it: %s" % shown,
                      "hookSpecificOutput": {"hookEventName": event, "additionalContext": msg}}))

try:
    if event == "PreToolUse":
        pre()
    elif event in ("PostToolUse", "PostToolUseFailure"):
        post()
except SystemExit:
    raise
except Exception:
    pass
sys.exit(0)
' <<<"$INPUT"
