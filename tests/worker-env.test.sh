#!/bin/bash
# /bin/bash tests/worker-env.test.sh
# Every wrapper that starts a model worker gives it an allow-list environment (scripts/worker-env.sh),
# never the caller's. Canary secrets, some under unremarkable names, are planted in this environment;
# each wrapper runs against a STUB provider CLI that records its own environment and the environment
# of commands it runs (sh, and zsh when present, which re-reads startup files). No canary may appear
# anywhere: the stub records, the wrapper's stdout and stderr, --out files. No real provider is called.
# Canary values are compared by grep -F and never printed.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/worker-env-test.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap '/bin/rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
command -v jq >/dev/null 2>&1 && command -v perl >/dev/null 2>&1 || { echo "SKIP: needs jq and perl"; exit 0; }

rnd() { od -An -N12 -tx1 /dev/urandom | tr -d ' \n'; }
C1=cnry$(rnd); C2=cnry$(rnd); C3=cnry$(rnd); C4=cnry$(rnd); C5=cnry$(rnd); CZ=cnry$(rnd); CX=cnry$(rnd); CG=cnry$(rnd); PV=pass$(rnd)
CANARIES="$C1 $C2 $C3 $C4 $C5 $CZ"
export MEGAVIBE_TEST_CANARY="$C1" BUILD_FLAVOR="$C2" DEPLOY_REGION_NOTE="$C3" ANTHROPIC_API_KEY="$C4" OPENAI_API_KEY="$C5"
export HOME="$T/home" CODEX_HOME="$T/home/.codex" STUB_LOG="$T/log" TMPDIR="$T/tmp"
mkdir -p "$HOME/.codex" "$STUB_LOG" "$TMPDIR" "$T/bin" "$T/proj" "$T/mh"
# A shell startup file that exports a secret: zsh reads .zshenv even for `zsh -c`.
printf 'export ZSHENV_PLANTED=%s\n' "$CZ" > "$HOME/.zshenv"
unset ZDOTDIR CODEX_API_KEY GEMINI_API_KEY MEGAVIBE_REVIEWER_ENV_PASS MEGAVIBE_REVIEWERS
export MEGAVIBE_AMASS_GATE=0
printf 'input\n' > "$T/proj/input.txt"

cat > "$T/bin/codex" <<'EOF'
#!/bin/bash
if [[ " $* " == *" --help "* ]]; then echo '      --ignore-rules'; exit 0; fi
d="$STUB_LOG/codex.$$"; mkdir -p "$d"
env > "$d/cli.env"
printf '%s\n' "$@" > "$d/argv"
cat > "$d/prompt"
/bin/sh -c env > "$d/cmd.env"
if command -v zsh >/dev/null 2>&1; then zsh -c env > "$d/zsh.env"; fi
printf '%s' "${CODEX_API_KEY:-}" > "$d/cxkey"
# the command lines of the stub's ancestors (the wrapper's supervisor): `ps` shows them to any process
p=$PPID; for i in 1 2 3 4; do [ -n "$p" ] && [ "$p" -gt 1 ] || break; ps -ww -o args= -p "$p" >> "$d/ancestors" 2>/dev/null; p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' '); done
o=''; prev=''
for a in "$@"; do [ "$prev" = -o ] && o=$a; [ "$prev" = --output-last-message ] && o=$a; prev=$a; done
[ -z "$o" ] || printf 'stub answer\n' > "$o"
echo 'stub progress on stderr'
EOF
cat > "$T/bin/claude" <<'EOF'
#!/bin/bash
if [ "${1:-}" = auth ]; then env > "$STUB_LOG/claude-auth.env"; echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0; fi
d="$STUB_LOG/claude.$$"; mkdir -p "$d"
env > "$d/cli.env"
printf '%s\n' "$@" > "$d/argv"
cat > "$d/prompt"
/bin/sh -c env > "$d/cmd.env"
if command -v zsh >/dev/null 2>&1; then zsh -c env > "$d/zsh.env"; fi
jq -cn '{type:"assistant",message:{content:[{type:"text",text:"stub answer"}]}}, {type:"result",is_error:false,result:"stub answer",total_cost_usd:0,num_turns:1}'
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
d="$STUB_LOG/curl.$$"; mkdir -p "$d"
printf '%s\n' "$@" > "$d/argv"
env > "$d/cli.env"
prev=''
for a in "$@"; do
  if [ "$prev" = -H ] && [ "${a#@}" != "$a" ]; then
    k=$(sed -n 's/^x-goog-api-key: //p' "${a#@}"); [ "$k" = "$GEMINI_EXPECT" ] && echo ok > "$d/keyok"
  fi
  prev=$a
done
p=$PPID; for i in 1 2 3 4; do [ -n "$p" ] && [ "$p" -gt 1 ] || break; ps -ww -o args= -p "$p" >> "$d/ancestors" 2>/dev/null; p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' '); done
jq -cn '{candidates:[{content:{parts:[{text:"stub answer"}]},finishReason:"STOP"}],usageMetadata:{promptTokenCount:10,candidatesTokenCount:2}}'
EOF
# The stubs cannot read STUB_LOG from their environment (the allow-list removes it): the path is written in.
for f in codex claude curl; do sed -i.bak "s|\$STUB_LOG|$STUB_LOG|g" "$T/bin/$f"; done
chmod +x "$T/bin/codex" "$T/bin/claude" "$T/bin/curl"
export PATH="$T/bin:$PATH"

# ps may be denied in a sandbox; the command-line checks need it
PS_OK=0; ps -ww -o args= -p $$ >/dev/null 2>&1 && PS_OK=1
[ "$PS_OK" = 1 ] || echo "note: ps unavailable here, command-line checks skipped"
seen_canary() { # files...: 0 when any canary occurs in any of them
  local c
  for c in $CANARIES; do grep -rqF -- "$c" "$@" 2>/dev/null && return 0; done
  return 1
}
last() { ls -dt "$STUB_LOG"/"$1".* 2>/dev/null | head -1; }
has() { grep -q "^$2=" "$1"; }

cd "$T/proj" || exit 2

# 1. codex-review.sh, strict (the /rehydrate and memo path)
"$REPO/scripts/codex-review.sh" --strict --timeout 20 --out "$T/o1" --prompt review input.txt > "$T/s1" 2> "$T/e1"; rc=$?
d=$(last codex)
check "codex-review strict ran" '[ $rc -eq 0 ] && [ -n "$d" ] && grep -q "stub answer" "$T/s1"'
check "codex-review strict: no canary in the CLI, its commands, output or logs" '! seen_canary "$d" "$T/s1" "$T/e1" "$T/o1"'
check "codex-review strict: PATH, HOME, CODEX_HOME arrive; ZDOTDIR is /var/empty" 'has "$d/cmd.env" PATH && has "$d/cmd.env" HOME && has "$d/cli.env" CODEX_HOME && grep -qx "ZDOTDIR=/var/empty" "$d/cli.env"'
check "codex-review strict: no login shell, KEY/SECRET/TOKEN filter on, codex key excluded" 'grep -qx allow_login_shell=false "$d/argv" && grep -qx shell_environment_policy.ignore_default_excludes=false "$d/argv" && grep -qF CODEX_API_KEY "$d/argv"'
check "codex-review: the brief names the minimal environment and the pass-through setting" 'grep -q "MEGAVIBE_REVIEWER_ENV_PASS" "$d/prompt" && grep -q "never print the environment" "$d/prompt"'
if command -v zsh >/dev/null 2>&1; then
  check "codex-review: a zsh started by the worker does not re-read ~/.zshenv" '[ -f "$d/zsh.env" ] && ! grep -q ZSHENV_PLANTED "$d/zsh.env"'
fi

# 2. codex-review.sh --as-reviewer (scratch sandbox)
"$REPO/scripts/codex-review.sh" --as-reviewer --timeout 20 --prompt review input.txt > "$T/s2" 2> "$T/e2"; rc=$?
d=$(last codex)
check "codex-review reviewer ran in scratch with the scratch TMPDIR" '[ $rc -eq 0 ] && grep -q "^TMPDIR=.*codex-review-scratch" "$d/cli.env"'
check "codex-review reviewer: no canary anywhere" '! seen_canary "$d" "$T/s2" "$T/e2"'

# 3. the codex credential reaches the codex CLI only (codex keeps it from commands: exclude policy, checked above)
CODEX_API_KEY="$CX" "$REPO/scripts/codex-review.sh" --strict --timeout 20 --prompt review input.txt > /dev/null 2> "$T/e3"; rc=$?
d=$(last codex)
check "CODEX_API_KEY reaches the codex CLI unchanged (compared, not printed)" '[ $rc -eq 0 ] && [ "$(cat "$d/cxkey")" = "$CX" ] && ! grep -qF -- "$CX" "$T/e3"'
if [ "$PS_OK" = 1 ]; then
  check "CODEX_API_KEY is in no ancestor's command line (ps)" '[ -s "$d/ancestors" ] && grep -q perl "$d/ancestors" && ! grep -qF -- "$CX" "$d/ancestors"'
fi

# 4. pass-through: named variables pass, are logged by name only; credential-like names and shell-startup names are refused
MVT_NEEDED="$PV" MVT_SERVICE_TOKEN="$C1" OPENAI_BASE_URL=https://x.invalid NODE_OPTIONS=--require=x MEGAVIBE_REVIEWER_ENV_PASS="MVT_NEEDED MVT_SERVICE_TOKEN ZDOTDIR OPENAI_BASE_URL NODE_OPTIONS MVT_UNSET 1bad" \
  "$REPO/scripts/codex-review.sh" --strict --timeout 20 --prompt review input.txt > /dev/null 2> "$T/e4"; rc=$?
d=$(last codex)
check "pass-through variable arrives in the CLI and its commands" '[ $rc -eq 0 ] && grep -qx "MVT_NEEDED=$PV" "$d/cmd.env"'
[ "$PS_OK" = 1 ] && check "pass-through value is in no ancestor's command line (ps)" '[ -s "$d/ancestors" ] && ! grep -qF -- "$PV" "$d/ancestors"'
check "pass-through is logged by name, never by value" 'grep -q "passing.*MVT_NEEDED" "$T/e4" && grep -q "MVT_UNSET(unset)" "$T/e4" && ! grep -qF -- "$PV" "$T/e4"'
check "credential-like, shell-startup and provider-configuration names are refused and reported" 'grep -q "refused.*MVT_SERVICE_TOKEN" "$T/e4" && grep -q "refused.*ZDOTDIR" "$T/e4" && grep -q "refused.*OPENAI_BASE_URL" "$T/e4" && grep -q "refused.*NODE_OPTIONS" "$T/e4" && ! has "$d/cli.env" OPENAI_BASE_URL && ! has "$d/cli.env" NODE_OPTIONS && ! has "$d/cli.env" MVT_SERVICE_TOKEN && grep -qx "ZDOTDIR=/var/empty" "$d/cli.env" && ! seen_canary "$d" "$T/e4"'

# 4b. the pass-through list is split, never globbed: a file named like a variable does not widen it
mkdir -p "$T/globdir" && touch "$T/globdir/MVT_GLOBBED" && cp input.txt "$T/globdir/"
( cd "$T/globdir" && MVT_GLOBBED="$C2" MEGAVIBE_REVIEWER_ENV_PASS='MVT_GLOB*' "$REPO/scripts/codex-review.sh" --strict --timeout 20 --prompt review input.txt > /dev/null 2> "$T/e4b" ); rc=$?
d=$(last codex)
check "pass-through names are not glob patterns" '[ $rc -eq 0 ] && ! has "$d/cli.env" MVT_GLOBBED && ! seen_canary "$d" "$T/e4b"'

# 5. second-opinion.sh goes through codex-review.sh
"$REPO/scripts/second-opinion.sh" --problem "is this right?" --timeout 20 input.txt > "$T/s5" 2> "$T/e5"; rc=$?
d=$(last codex)
check "second-opinion: no canary anywhere" '[ $rc -eq 0 ] && ! seen_canary "$d" "$T/s5" "$T/e5"'

# 6. claude-review.sh (read tools: no seatbelt, so the stub may log outside its scratch dir)
CLAUDE_REVIEW_CLAUDE="$T/bin/claude" "$REPO/scripts/claude-review.sh" --tools read --timeout 30 --out "$T/o6" --prompt review input.txt > "$T/s6" 2> "$T/e6"; rc=$?
d=$(last claude)
check "claude-review ran" '[ $rc -eq 0 ] && [ -n "$d" ] && grep -q "stub answer" "$T/s6"'
check "claude-review: no canary in the CLI, its commands, the login check, output or logs" '! seen_canary "$d" "$STUB_LOG/claude-auth.env" "$T/s6" "$T/e6" "$T/o6"'
check "claude-review: PATH and HOME arrive, ZDOTDIR is /var/empty, the brief names the pass-through" 'has "$d/cmd.env" PATH && has "$d/cmd.env" HOME && grep -qx "ZDOTDIR=/var/empty" "$d/cli.env" && grep -q MEGAVIBE_REVIEWER_ENV_PASS "$d/prompt"'
MVT_NEEDED="$PV" MEGAVIBE_REVIEWER_ENV_PASS="MVT_NEEDED" CLAUDE_REVIEW_CLAUDE="$T/bin/claude" "$REPO/scripts/claude-review.sh" --tools read --timeout 30 --prompt review input.txt > /dev/null 2> "$T/e6b"; rc=$?
d=$(last claude)
check "claude-review: pass-through works and is logged by name only" '[ $rc -eq 0 ] && grep -qx "MVT_NEEDED=$PV" "$d/cmd.env" && grep -q "passing.*MVT_NEEDED" "$T/e6b" && ! grep -qF -- "$PV" "$T/e6b"'

# 7. the context watcher's codex call
python3 -I - "$REPO/scripts/context-watcher.py" > "$T/s7" 2> "$T/e7" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("cw", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m._call_codex("extract decisions", 30))
EOF
rc=$?
d=$(last codex)
check "context-watcher codex call: no canary, policy flags present" '[ $rc -eq 0 ] && ! seen_canary "$d" "$T/s7" "$T/e7" && grep -qx allow_login_shell=false "$d/argv" && grep -qx "ZDOTDIR=/var/empty" "$d/cli.env"'

# 8. usage-probe.sh
before=$(ls -d "$STUB_LOG"/codex.* | wc -l)
CODEX_API_KEY="$CX" MEGAVIBE_HOME="$T/mh" MEGAVIBE_CODEX_HOME="$T/home/.codex-empty" MEGAVIBE_CODEX_BIN=codex "$REPO/scripts/usage-probe.sh" run > "$T/s8" 2> "$T/e8"; rc=$?
d=$(last codex)
[ "$PS_OK" = 1 ] && check "usage-probe: CODEX_API_KEY is in no ancestor's command line (ps)" '[ -s "$d/ancestors" ] && grep -q perl "$d/ancestors" && ! grep -qF -- "$CX" "$d/ancestors"'
check "usage-probe ran codex once, with no canary and the policy flags" '[ $rc -eq 0 ] && [ "$(ls -d "$STUB_LOG"/codex.* | wc -l)" -gt "$before" ] && ! seen_canary "$d" "$T/s8" "$T/e8" && grep -qx allow_login_shell=false "$d/argv"'

# 9. gemini-review.sh: no command execution, but its key must not be on curl's command line
GEMINI_API_KEY="$CG" GEMINI_EXPECT="$CG" MEGAVIBE_REVIEWERS=all MEGAVIBE_HOME="$T/mh" \
  "$REPO/scripts/gemini-review.sh" --as-reviewer --prompt review input.txt > "$T/s9" 2> "$T/e9"; rc=$?
d=$(last curl)
check "gemini-review: the key reaches curl in a header file, not in argv" '[ $rc -eq 0 ] && [ -f "$d/keyok" ] && ! grep -qF -- "$CG" "$d/argv" && ! grep -qF -- "$CG" "$T/s9" "$T/e9"'

# 9b. pick-gemini-model.sh: the key from the environment only, to curl in a header file
GEMINI_API_KEY="$CG" GEMINI_EXPECT="$CG" "$REPO/scripts/pick-gemini-model.sh" > "$T/s9b" 2> "$T/e9b"; rc=$?
d=$(last curl)
check "pick-gemini-model: the key reaches curl in a header file, not in argv" '[ $rc -eq 0 ] && [ -f "$d/keyok" ] && ! grep -qF -- "$CG" "$d/argv" && ! grep -qF -- "$CG" "$T/s9b" "$T/e9b"'
[ "$PS_OK" = 1 ] && check "pick-gemini-model: the key is on no ancestor command line (ps)" '[ -s "$d/ancestors" ] && ! grep -qF -- "$CG" "$d/ancestors"'
"$REPO/scripts/pick-gemini-model.sh" "$CG" > /dev/null 2> "$T/e9c"; rc=$?
check "pick-gemini-model refuses a key on its command line, without echoing it" '[ $rc -eq 2 ] && ! grep -qF -- "$CG" "$T/e9c"'
check "setup.sh passes the Gemini key to the picker in the environment, not as an argument" '! grep -q "pick-gemini-model.sh\" \"\$GEMINI_API_KEY\"" "$REPO/setup.sh" && grep -q "GEMINI_API_KEY=\"\$GEMINI_API_KEY\" bash \"\$SCRIPT_DIR/scripts/pick-gemini-model.sh\"" "$REPO/setup.sh"'

# 10. the helper refuses an unknown provider, and a missing helper stops the wrapper before codex starts
check "worker-env.sh rejects an unknown provider" '! bash "$REPO/scripts/worker-env.sh" nope -- true 2>/dev/null'
mkdir -p "$T/lone"; cp "$REPO/scripts/codex-review.sh" "$T/lone/"
before=$(ls -d "$STUB_LOG"/codex.* | wc -l)
bash "$T/lone/codex-review.sh" --strict --timeout 20 --prompt review input.txt > /dev/null 2> "$T/e10"; rc=$?
check "codex-review without worker-env.sh refuses and starts nothing" '[ $rc -ne 0 ] && grep -q "worker-env.sh is missing" "$T/e10" && [ "$(ls -d "$STUB_LOG"/codex.* | wc -l)" = "$before" ]'

printf 'worker-env: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
