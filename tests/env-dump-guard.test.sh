#!/bin/bash
# /bin/bash tests/env-dump-guard.test.sh
# template/.claude/hooks/env-dump-guard.sh: refuses a Bash command that prints the whole environment
# into the tool result, passes heredoc bodies and quoted text through untouched, and flags a dump
# that reached a tool result by variable NAME only. Also: the rewriting PreToolUse hooks leave a
# heredoc full of shell-looking text byte for byte, and none of them produces a dump command.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
H="$REPO/template/.claude/hooks"
G="$H/env-dump-guard.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/env-dump-guard-test.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap '/bin/rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "SKIP: needs jq and python3"; exit 0; }

pre() { jq -nc --arg c "$1" '{tool_name:"Bash",hook_event_name:"PreToolUse",tool_input:{command:$c}}' | bash "$G" >/dev/null 2>"$T/err"; }
blocks() { if pre "$1"; then bad "should block: $1"; else [ $? -eq 2 ] && grep -q 'env-dump-guard' "$T/err" && ok || bad "should block with exit 2: $1"; fi; }
passes() { if pre "$1"; then ok; else bad "should pass: $1"; fi; }

blocks 'env'
blocks 'env FOO='
blocks 'env -u FOO'
blocks 'env 2>/dev/null'
blocks 'X=1 env'
blocks '/usr/bin/env'
blocks 'printenv'
blocks 'export'
blocks 'export -p'
blocks 'set'
blocks 'declare -p'
blocks 'declare -x'
blocks 'typeset -x'
blocks 'cd /tmp && env'
blocks 'ls; set'
blocks 'true || printenv'
blocks 'for run in ok fail; do case $run in ok) env FOO= ;; esac; echo "== $run"; done'
blocks $'echo start\nenv\necho end'
blocks $'true;\tenv'
blocks 'env -- printenv'
blocks 'env printenv'
blocks 'env A=1 env'
blocks 'nice env'
blocks 'env -0'
blocks '(env)'
blocks '{ env; }'
blocks 'if true; then env; fi'
blocks '{ env; } ; echo hi > "$TMPDIR/x"'
blocks '(cd /tmp && env); ls > "$TMPDIR/x"'
blocks '(cd /tmp && env); ls'
blocks '{ env;}'
passes '(cd /tmp && env)>snapshot.txt'
passes 'env 1>&2 2>/dev/null >snapshot.txt'
passes '(env) > snapshot.txt'
passes '{ env; } > snapshot.txt'
passes 'if true; then env; fi > snapshot.txt'
passes 'while false; do env; done >> snapshot.txt'
blocks '(env) | wc -l'
blocks '(env) | cut -d= -f1'
passes '{ (env); } > snapshot.txt'
passes '(cd /tmp && env) 2>/dev/null > snapshot.txt'

blocks 'env | cut -d= -f1'
blocks 'env | sort'
blocks 'env | grep -i key'
blocks 'env | head -50'
blocks 'set | head'
blocks 'export -p | grep KEY'
blocks 'env | tee /dev/stderr'
blocks 'printenv | less'
blocks '(env | sort)'
blocks '{ env; } | sort'
blocks 'env | tee /dev/stderr | wc -l'
blocks 'env | sort >&2 | wc -l'
blocks 'env | tee /tmp/envcopy | grep -c PATH'
blocks 'env 3> trace.txt'
blocks 'env >/dev/stdout'
blocks '(env) >/dev/stdout'
blocks 'env > /proc/self/fd/1'
blocks 'env > /dev/fd/3'
blocks 'export --'
blocks 'export -p --'
blocks '(env >&2) > snapshot.txt'
blocks '{ env >&2; } > snapshot.txt'
blocks '(env >&2) | wc -l'
blocks 'env >&2 | wc -l'
blocks '(env) 1>&2 | wc -l'
passes 'env --help'
blocks 'env | md5 -p'
blocks 'command -- env'
blocks $'# inspect environment\nenv'
blocks $'# check\nprintenv'
blocks $'# x\nenv FOO='
blocks $'# x\nenv | head'
blocks $'ls -la # list files\nenv'
blocks $'cd /tmp  # go there\n\n# now dump\nset'
passes $'# show one variable\nprintenv HOME'
passes $'# run with a flag\nenv FOO=1 make'
passes 'echo "a # not a comment"; printenv HOME'
passes $'echo "line one\nline two" > notes.txt'
blocks 'command -p env'
blocks 'command -p printenv'
blocks 'command -- env | grep KEY'
passes 'command -v env'
passes 'command -V printenv'
passes 'env -S "printenv NAME"'
passes 'env -S "A=1 make test"'
passes 'env --split-string="printenv HOME"'
blocks 'env -S "A=1"'
blocks 'env -S "env"'
blocks 'env FOO=1 BAR=2'
blocks 'FOO=1 BAR=2 env'
passes 'printenv HOME'
passes 'echo "$HOME"'
passes '[ -n "${GITHUB_TOKEN+x}" ] && echo set'
passes 'test -n "${NAME+x}"'
passes 'env > snapshot.txt'
passes '{ env; } > snapshot.txt'
passes 'if true; then env; fi > snapshot.txt'
blocks '(env) | grep -q PATH'
blocks 'env | grep -e -c'
blocks 'env | grep -e -c KEY'
blocks 'env | grep -ec'
blocks 'env | wc -l --files0-from=-'
blocks 'env | rg -c KEY'
blocks 'env | md5'
blocks 'env | shasum -a 256'
blocks 'env | grep -c KEY'
blocks 'env | grep -qE "^KEY="'
blocks 'env | grep -c -e KEY'
blocks 'env | grep --count KEY'
blocks 'env | wc -lc'
passes 'env --version'
passes 'printenv --help'
passes 'printenv --version'
blocks 'env -0'
blocks 'printenv -0'
blocks '{ env; } 1>&2 | wc -l'
blocks '((env) >&2) > snapshot.txt'
passes "awk 'BEGIN{for (k in ENVIRON) print k}'"
passes 'env > snapshot.txt 2>&1'
blocks 'env | sort 2>&1 | wc -l'
passes $'cat > generated.txt <<\'END-TEXT\'\nenv\nEND-TEXT'
passes $'cat > g.txt <<"my doc"\nprintenv\nmy doc'
passes $'cat > g.txt <<\\EOF\nset\nEOF'
passes $'cat > g.txt <<END.TXT\nexport\nEND.TXT'
blocks $'cat > g.txt <<END-TEXT\nhello\nEND-TEXT\nenv'
passes 'export -- FOO=1'
blocks 'env > snapshot.txt >&2'
blocks 'env > snapshot.txt 1>&2'
passes 'env 2>/dev/null >&2'
passes 'env >/dev/null'
passes 'env &> snapshot.txt'
passes 'env >& snapshot.txt'
blocks 'env &> /dev/stderr'
blocks "env | sed -e p -e 's/=.*//'"
blocks "env | sed 's/=.*//' snapshot.txt"
blocks "env | sed -n 's/=.*//p'"
blocks "env | sed -e 's/=.*//'"
blocks 'env | cut -d= -f1 --complement'
blocks "env | awk -F= '{print \$1}' /etc/hosts"
passes $'case x in\n  env|printenv) echo ok;;\nesac'
passes 'case x in env|printenv) echo ok;; esac'
passes $'case x in\n  a) echo a;;\n\n  env) echo b;;\nesac'
blocks 'case x in a) echo;; esac; env'
blocks $'case x in\n  a) env;;\nesac'
blocks 'env | cut -d= -f1 | sort'
blocks 'env | sort | cut -d= -f1'
blocks 'env | cut -d "=" -f 1'
blocks "env | sed 's/=.*//'"
blocks "env | awk -F= '{print \$1}'"
blocks 'env | wc -l'
blocks 'env | grep -c PATH'
blocks 'env | grep -q HOME && echo set'
blocks 'env | sort > snapshot.txt'
blocks 'env | tee snapshot.txt >/dev/null'
blocks '(env | sort) > snapshot.txt'
blocks '{ env; } | wc -l'
passes $'docker exec box \\\n  env'
passes $'make test \\\n  set'
blocks $'echo hi \\\n; env'
passes 'env > "$TMPDIR/env.txt"'
passes 'printenv HOME'
passes 'env A=1 python3 x.py'
passes 'env -u FOO make test'
passes 'env -i PATH=/bin sh -c true'
passes 'export FOO=1'
passes 'set -euo pipefail'
passes 'set -- a b'
passes 'declare -f myfn'
passes 'declare -A map'
passes 'echo "env"'
passes 'git commit -m "run env to see what is set"'
passes 'grep -rn env scripts/'
passes 'conda env list'
passes 'docker run --env FOO=1 img'
passes ''
passes 'case $m in get) a;; set) b;; esac'
passes $'case $m in\n  env) echo x;;\n  *) echo y;;\nesac'

# A heredoc whose body carries shell-looking text as data, edited by python.
HEREDOC=$(cat <<'X'
F=/tmp/doc; cd $F && python3 - <<'EOF'
from pathlib import Path
d = Path("notes.md"); t = d.read_text()
line = ('[ ! -e /srv/data ] && ok= && for f in alpha:a beta:b; do mkdir -p "/srv/data/${f%%:*}" '
        '&& cp "$SRC_DIR/${f#*:}" "/srv/data/${f%%:*}"; done')
stop = 'make stop SERVICE="$SERVICE_NAME"'
dump = 'env FOO= ; export ; set ; printenv ; ls'
d.write_text(t + line + stop + dump)
EOF
X
)
passes "$HEREDOC"
blocks "$HEREDOC"$'\nenv FOO='

# Rewriting PreToolUse hooks leave that command byte for byte (fake HOME: no cloud-token config).
mkdir -p "$T/proj/.agent" "$T/home"
in=$(jq -nc --arg c "$HEREDOC" --arg d "$T/proj" '{tool_name:"Bash",hook_event_name:"PreToolUse",session_id:"t",cwd:$d,tool_input:{command:$c}}')
for hook in rm-to-trash truncate-verbose-bash cloud-token; do
  out=$(cd "$T/proj" && printf '%s' "$in" | HOME="$T/home" CLAUDE_PROJECT_DIR="$T/proj" bash "$H/$hook.sh" 2>/dev/null)
  new=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null)
  if [ -z "$new" ] || [ "$new" = "$HEREDOC" ]; then ok; else bad "$hook rewrote a heredoc command"; fi
  if [ -n "$new" ] && ! pre "$new"; then bad "$hook output contains an environment dump"; fi
done

# PostToolUse: a dump in a result is reported by name, never by value; ordinary output is not.
SV=val$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
dump=$(printf 'PATH=/usr/bin\nHOME=/h\nSHELL=/bin/zsh\nUSER=u\nPWD=/p\nLANG=C\nTERM=x\nA1=1\nA2=2\nA3=3\nA4=4\nCANARY_API_KEY=%s\nCANARY_PASSWORD=%s\nCANARY_MONKEY=%s\n' "$SV" "$SV" "$SV")
post() { jq -nc --arg o "$1" '{tool_name:"Bash",hook_event_name:"PostToolUse",tool_response:{stdout:$o,stderr:"",interrupted:false}}' | bash "$G"; }
msg=$(post "$dump")
if printf '%s' "$msg" | jq -e '.systemMessage and (.hookSpecificOutput.additionalContext | test("CANARY_API_KEY") and test("CANARY_PASSWORD") and (test("CANARY_MONKEY") | not))' >/dev/null 2>&1; then ok; else bad "dump not reported with its credential names"; fi
if printf '%s' "$msg" | grep -qF -- "$SV"; then bad "report contains a value"; else ok; fi
bash_dump=$(printf '%s\n' "$dump" | sed 's/^/declare -x /')
if post "$bash_dump" | grep -q CANARY_API_KEY; then ok; else bad "declare -x form not recognised"; fi
# env -0 separates with NUL; bash $(...) would drop the NULs, so the JSON is built by python
if printf '%s' "$dump" | python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","hook_event_name":"PostToolUse","tool_response":{"stdout":sys.stdin.read().replace("\n","\0"),"stderr":""}}))' | bash "$G" | grep -q CANARY_API_KEY; then ok; else bad "NUL-separated dump (env -0) not recognised"; fi
if [ -z "$(post $'PATH=/bin\nHOME=/h\nCANARY_API_KEY=x\n')" ]; then ok; else bad "a few assignments reported as a dump"; fi
if [ -z "$(post "$(printf 'A%d=1\n' $(seq 1 30))")" ]; then ok; else bad "a list without PATH/HOME reported as a dump"; fi
if [ -z "$(jq -nc '{tool_name:"Read",hook_event_name:"PostToolUse",tool_response:"PATH=/bin"}' | bash "$G")" ]; then ok; else bad "non-Bash tool inspected"; fi
# A command that exits non-zero is a failed call (PostToolUseFailure); its output is in "error".
pf=$(jq -nc --arg o "Exit code 1"$'\n'"$dump" '{tool_name:"Bash",hook_event_name:"PostToolUseFailure",error:$o,is_interrupt:false}' | bash "$G")
if printf '%s' "$pf" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUseFailure"' >/dev/null && printf '%s' "$pf" | grep -q CANARY_API_KEY && ! printf '%s' "$pf" | grep -qF -- "$SV"; then ok; else bad "dump in a failed call not reported, or reported with a value"; fi
if jq -e '.hooks.PostToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | endswith("env-dump-guard.sh"))' "$REPO/template/.claude/settings.json" >/dev/null; then ok; else bad "env-dump-guard not registered for PostToolUse"; fi
if jq -e '.hooks.PostToolUseFailure[] | select(.matcher == "Bash") | .hooks[] | select(.command | endswith("env-dump-guard.sh"))' "$REPO/template/.claude/settings.json" >/dev/null; then ok; else bad "env-dump-guard not registered for PostToolUseFailure"; fi

printf 'env-dump-guard: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
