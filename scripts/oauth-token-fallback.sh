#!/usr/bin/env bash
# oauth-token-fallback.sh — print a stored long-lived Claude token, but ONLY when the login is about to lapse.
#
#   oauth-token-fallback.sh            prints the token on stdout and exits 0, or prints nothing and exits 1
#   oauth-token-fallback.sh --lookup   the same without the login condition below: the caller has decided
#
# The launcher exports the result as CLAUDE_CODE_OAUTH_TOKEN for the session it starts, so a
# login that lapses overnight no longer ends an unattended window (`/login` cannot be run over
# Remote Control). The token comes from `claude setup-token`; the user stores it once.
#
# Why a fallback and not always: Claude Code uses the token in place of the login whenever it is set,
# and its docs say these tokens "can't establish Remote Control sessions" and cannot fetch claude.ai
# connectors. So a healthy login is left alone, and the launcher drops --remote-control when it uses it.
#
# Uses the token only when ALL hold (any miss prints nothing, exit 1):
#   - CLAUDE_CODE_OAUTH_TOKEN is not already set (an explicit value always wins)
#   - MEGAVIBE_OAUTH_TOKEN_FALLBACK is not 0
#   - claude-auth-check.sh, reading `claude auth status`, reports the login expired, expiring inside the
#     horizon, or absent (exit 1; horizon MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS, default 24; "unknown" and
#     a reading taken from a stored record alone do not count)
#   - a token is found: a file named by MEGAVIBE_OAUTH_TOKEN_FILE, else (macOS) the first of the
#     Keychain services in MEGAVIBE_OAUTH_TOKEN_KEYCHAIN (space separated; default
#     "megavibe:CLAUDE_CODE_OAUTH_TOKEN"), read through `security`
#     with a 5 s bound per service. A "b64:" prefix is decoded and CR/LF removed. The value must look
#     like a setup-token token (sk-ant-oat, then letters, digits, _ . -; 40 to 512 bytes, one line); a service whose
#     value does not, or whose Keychain item was last modified over MEGAVIBE_OAUTH_TOKEN_MAX_AGE_DAYS (default
#     330) ago, is skipped and the next one tried. A configured file that is missing or invalid
#     ends the search (the Keychain is not consulted when a file is named).
# The token is never written to a file or logged; the one-line notice on stderr names only the source.
set -uo pipefail
set +x   # the value passes through variables here; an inherited xtrace must not echo it
set +a            # nor an inherited allexport hand them to children,
unset raw tok v   # nor a name the user has exported, which would keep its export mark

[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && exit 1
[ "${MEGAVIBE_OAUTH_TOKEN_FALLBACK:-1}" = 0 ] && exit 1
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# The auth check bounds its own calls; the outer bound here keeps a hang anywhere in it from blocking a launch.
# Without perl there is no bound, so the fallback does nothing (a launch must never wait on it).
bounded() { command -v perl >/dev/null 2>&1 || return 1; perl -e 'alarm shift; exec @ARGV' "$@"; }
command -v perl >/dev/null 2>&1 || exit 1
# --lookup: the caller has already decided to use the token (the launcher's login step).
if [ "${1:-}" != --lookup ]; then
  check_rc=0   # an exported errexit (SHELLOPTS) must not end the script on the check's expected exit 1
  check_out=$(bounded 30 bash "$HERE/claude-auth-check.sh" "${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-24}" --quiet 2>/dev/null) || check_rc=$?
  [ "$check_rc" = 1 ] || exit 1
  # Only the reading from `claude auth status` triggers it: a failed status call that falls back to a stale
  # stored record must not replace a login that still works.
  case "$check_out" in *"(claude auth status)"*) ;; *) exit 1 ;; esac
fi

# normalize RAW: prints the token when RAW (after an optional b64: decode and CR/LF removal) looks like one.
normalize() {
  local v="$1"
  case "$v" in b64:*) v=$(printf '%s' "${v#b64:}" | { base64 -d 2>/dev/null || base64 -D 2>/dev/null; }) || return 1 ;; esac
  v="${v%$'\n'}"; v="${v%$'\r'}"
  case "$v" in *$'\n'*|*$'\r'*) return 1 ;; esac
  [ "${#v}" -ge 40 ] && [ "${#v}" -le 512 ] || return 1
  case "$v" in sk-ant-oat*) ;; *) return 1 ;; esac
  case "$v" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
  printf '%s' "$v"
}

# token_fresh SERVICE: false when the Keychain item was last modified more than
# MEGAVIBE_OAUTH_TOKEN_MAX_AGE_DAYS (default 330) ago: a `setup-token` token lasts about a year, and an
# old one is likelier revoked or expired than a fresh one. An item whose date cannot be read is allowed.
token_fresh() {
  local max="${MEGAVIBE_OAUTH_TOKEN_MAX_AGE_DAYS:-330}" m ep now
  case "$max" in ''|*[!0-9]*) return 0 ;; esac
  m=$(bounded 5 security find-generic-password -s "$1" 2>/dev/null | sed -n 's/.*"mdat"<timedate>=0x[0-9A-Fa-f]* *"\([0-9]\{14\}\)Z.*/\1/p' | head -n 1)
  [ -n "$m" ] || return 0
  ep=$(date -u -j -f '%Y%m%d%H%M%S' "$m" +%s 2>/dev/null || date -u -d "${m:0:4}-${m:4:2}-${m:6:2} ${m:8:2}:${m:10:2}:${m:12:2}" +%s 2>/dev/null) || return 0
  now="${MEGAVIBE_NOW:-$(date +%s)}"
  [ $(( (now - ep) / 86400 )) -le "$max" ]
}

tok=""; src=""
if [ -n "${MEGAVIBE_OAUTH_TOKEN_FILE:-}" ]; then
  if [ -f "$MEGAVIBE_OAUTH_TOKEN_FILE" ]; then
    tok=$(normalize "$(head -c 1024 "$MEGAVIBE_OAUTH_TOKEN_FILE" 2>/dev/null)") && src="file" || tok=""   # a file with a second line is refused
  fi
elif command -v security >/dev/null 2>&1; then
  for svc in ${MEGAVIBE_OAUTH_TOKEN_KEYCHAIN:-megavibe:CLAUDE_CODE_OAUTH_TOKEN}; do
    raw=$(bounded 5 security find-generic-password -s "$svc" -w 2>/dev/null) || raw=""
    [ -n "$raw" ] || continue
    if tok=$(normalize "$raw") && token_fresh "$svc"; then src="keychain"; break; fi
    tok=""
  done
fi
[ -n "$tok" ] || exit 1

echo "megavibe: the Claude login is absent, expires inside ${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-24} h, or could not be read; this session uses the stored long-lived token ($src)" >&2
printf '%s\n' "$tok"
