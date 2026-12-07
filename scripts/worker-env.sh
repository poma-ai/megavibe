#!/usr/bin/env bash
# worker-env.sh: the environment megavibe gives every model worker it starts
# (a Codex or Claude reviewer, a re-hydration or summary call, the context
# watcher's extraction call, the usage probe).
#
# Why: a worker can run commands (a reviewer runs harnesses), and whatever a
# command prints goes to the worker's model provider and into the provider CLI's
# own session log. A worker that inherits the caller's environment therefore
# exposes every secret in it as soon as one command prints an environment. So
# the worker's environment is built from EMPTY (env -i) plus an allow-list of
# what the CLIs need: a deny-list by name cannot work, because secrets have
# arbitrary names.
#
# Allow-list, every provider: PATH HOME USER LOGNAME SHELL TERM LANG LC_ALL
#   LC_CTYPE TMPDIR TZ, the proxy variables (HTTPS_PROXY HTTP_PROXY NO_PROXY
#   ALL_PROXY, upper and lower case) and the CA variables (NODE_EXTRA_CA_CERTS
#   SSL_CERT_FILE SSL_CERT_DIR).
#   claude adds CLAUDE_CONFIG_DIR (the login itself is the saved claude.ai login).
#   Every worker gets ZDOTDIR=/var/empty (root-owned, empty; absent on most Linux
#   systems, which zsh treats the same): a shell the worker starts re-reads the
#   user's startup files otherwise, and zsh reads .zshenv even when it is neither
#   a login nor an interactive shell, so a secret exported there would come back.
#   Bash reads no startup file for `bash -c` unless BASH_ENV says so, and BASH_ENV
#   is not passed.
#   codex adds CODEX_HOME and CODEX_API_KEY, the one credential variable `codex
#   exec` reads (a saved `codex login` under CODEX_HOME needs none). Callers keep
#   the key out of the sandbox where Codex runs commands with MV_CODEX_POLICY.
#
# Pass-through: MEGAVIBE_REVIEWER_ENV_PASS="NAME1 NAME2" adds those variables
#   for a harness that needs a project variable. Each passed name is reported on
#   stderr by name, never by value. A name that looks like a credential (KEY,
#   TOKEN, SECRET, PASSW, CREDENTIAL, AUTH, COOKIE, SESSION, PRIVATE) or is not a
#   plain identifier is refused and reported, as a second net only; so are
#   ZDOTDIR, BASH_ENV and ENV, which would bring the shell startup files back,
#   and provider configuration that could redirect the CLI or load code into it
#   (OPENAI_*, ANTHROPIC_*, CODEX_*, CLAUDE_*, GEMINI_*, *BASE_URL*, *ENDPOINT*,
#   NODE_OPTIONS, LD_*, DYLD_*).
#
# Use, sourced:  . worker-env.sh; mv_worker_env codex; "${MV_WORKER_ENV[@]}" codex exec ...
# Use, as a command (Python callers): worker-env.sh codex|claude|plain -- CMD [ARGS...]

MV_WORKER_BASE_VARS="PATH HOME USER LOGNAME SHELL TERM LANG LC_ALL LC_CTYPE TMPDIR TZ HTTPS_PROXY HTTP_PROXY NO_PROXY ALL_PROXY https_proxy http_proxy no_proxy all_proxy NODE_EXTRA_CA_CERTS SSL_CERT_FILE SSL_CERT_DIR"
# Codex runs model-issued commands with the CLI's environment minus these: its
# default KEY/SECRET/TOKEN name filter on, its own credential named, and no login
# shell (a login shell re-reads the user's .zprofile / .bash_profile and brings
# back what env -i removed; checked with codex-cli 0.173.0: a variable exported
# in .zprofile reached the command with the login shell and not without it).
MV_CODEX_POLICY=(-c allow_login_shell=false -c shell_environment_policy.ignore_default_excludes=false -c 'shell_environment_policy.exclude=["CODEX_API_KEY","OPENAI_API_KEY"]')

# mv_worker_env PROVIDER: sets MV_WORKER_ENV=(env -i NAME=value ...). Returns 2 on an unknown provider.
mv_worker_env() {
  local extra _v _n _pass="" _refused=""
  case "${1:-}" in
    claude) extra="CLAUDE_CONFIG_DIR" ;;
    codex)  extra="CODEX_HOME CODEX_API_KEY" ;;
    plain)  extra="" ;;
    *) printf 'worker-env: unknown provider: %s\n' "${1:-}" >&2; return 2 ;;
  esac
  MV_WORKER_ENV=(env -i ZDOTDIR=/var/empty)
  for _v in $MV_WORKER_BASE_VARS $extra; do
    if [ -n "${!_v+x}" ]; then MV_WORKER_ENV+=("$_v=${!_v}"); fi
  done
  local -a _names=()
  read -r -a _names <<< "${MEGAVIBE_REVIEWER_ENV_PASS:-}"   # split on blanks, never glob
  for _n in ${_names[@]+"${_names[@]}"}; do
    if ! [[ "$_n" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then _refused+=" (not a variable name)"; continue; fi
    case "$(printf '%s' "$_n" | tr '[:lower:]' '[:upper:]')" in
      *KEY*|*TOKEN*|*SECRET*|*PASSW*|*CREDENTIAL*|*AUTH*|*COOKIE*|*SESSION*|*PRIVATE*) _refused+=" $_n"; continue ;;
    esac
    case "$_n" in ZDOTDIR|BASH_ENV|ENV) _refused+=" $_n"; continue ;; esac   # would re-read shell startup files
    # provider configuration (an endpoint, a model provider switch) and code injected into the CLI itself
    case "$(printf '%s' "$_n" | tr '[:lower:]' '[:upper:]')" in
      OPENAI_*|ANTHROPIC_*|CODEX_*|CLAUDE_*|GEMINI_*|*BASE_URL*|*ENDPOINT*|NODE_OPTIONS|LD_*|DYLD_*) _refused+=" $_n"; continue ;;
    esac
    case " $MV_WORKER_BASE_VARS $extra " in *" $_n "*) continue ;; esac
    if [ -n "${!_n+x}" ]; then MV_WORKER_ENV+=("$_n=${!_n}"); _pass+=" $_n"; else _pass+=" $_n(unset)"; fi
  done
  if [ -n "$_pass" ]; then printf 'worker-env: passing to the %s worker (MEGAVIBE_REVIEWER_ENV_PASS):%s\n' "$1" "$_pass" >&2; fi
  if [ -n "$_refused" ]; then printf 'worker-env: refused from MEGAVIBE_REVIEWER_ENV_PASS (a credential, provider configuration or shell startup name, or not a name; never passed):%s\n' "$_refused" >&2; fi
  return 0
}

# The note every worker brief carries, so a failing harness is reported rather than worked around.
MV_WORKER_ENV_NOTE='Your environment is deliberately minimal: PATH, HOME, locale, TMPDIR, proxy settings and your own CLI configuration only, no project or user variables. If a command fails because a variable is missing, say so in your answer and name the variable; the caller can pass it with MEGAVIBE_REVIEWER_ENV_PASS. Never ask for, search for or print credentials, and never print the environment.'

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  [ $# -ge 3 ] && [ "$2" = -- ] || { echo "usage: worker-env.sh codex|claude|plain -- CMD [ARGS...]" >&2; exit 2; }
  _p=$1; shift 2
  mv_worker_env "$_p" || exit 2
  exec "${MV_WORKER_ENV[@]}" "$@"
fi
