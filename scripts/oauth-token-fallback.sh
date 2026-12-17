#!/usr/bin/env bash
# oauth-token-fallback.sh — print a stored long-lived Claude token, but ONLY when the login is about to lapse.
#
#   oauth-token-fallback.sh            prints the token on stdout and exits 0, or prints nothing and exits 1
#
# The launcher exports the result as CLAUDE_CODE_OAUTH_TOKEN for the session it starts, so a
# login that lapses overnight no longer ends an unattended window (`/login` cannot be run over
# Remote Control). The token comes from `claude setup-token`; the user stores it once.
#
# Why a fallback and not always: a `setup-token` token is a headless inference credential, and
# Claude Code uses it in place of the login whenever it is set. Features that need the full login
# (for instance Remote Control) may not work under it, so a healthy login is left alone.
#
# Uses the token only when ALL hold (any miss prints nothing, exit 1):
#   - CLAUDE_CODE_OAUTH_TOKEN is not already set (an explicit value always wins)
#   - MEGAVIBE_OAUTH_TOKEN_FALLBACK is not 0
#   - claude-auth-check.sh reports the login expired, expiring inside the horizon, or absent
#     (exit 1; horizon MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS, default 48; "unknown" is not a trigger)
#   - a token is found: a file named by MEGAVIBE_OAUTH_TOKEN_FILE, else (macOS) the first of the
#     Keychain services in MEGAVIBE_OAUTH_TOKEN_KEYCHAIN (space separated; default
#     "megavibe:CLAUDE_CODE_OAUTH_TOKEN armor:CLAUDE_CODE_OAUTH_TOKEN"), read through `security`
#     with a 5 s bound per service. A "b64:" prefix is decoded and CR/LF removed. The value must look
#     like a token (sk-ant- followed by letters, digits, _ . -, at most 512 bytes); a service whose
#     value does not is skipped and the next one tried. A configured file that is missing or invalid
#     ends the search (the Keychain is not consulted when a file is named).
# The token is never written to a file or logged; the one-line notice on stderr names only the source.
set -uo pipefail

[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && exit 1
[ "${MEGAVIBE_OAUTH_TOKEN_FALLBACK:-1}" = 0 ] && exit 1
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# The auth check bounds its own calls; the outer bound here keeps a hang anywhere in it from blocking a launch.
bounded() { if command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV' "$@"; else "${@:2}"; fi; }
bounded 30 bash "$HERE/claude-auth-check.sh" "${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-48}" --quiet >/dev/null 2>&1
[ "$?" = 1 ] || exit 1

# normalize RAW: prints the token when RAW (after an optional b64: decode and CR/LF removal) looks like one.
normalize() {
  local v="$1"
  case "$v" in b64:*) v=$(printf '%s' "${v#b64:}" | { base64 -d 2>/dev/null || base64 -D 2>/dev/null; }) || return 1 ;; esac
  v=$(printf '%s' "$v" | tr -d '\r\n')
  [ "${#v}" -le 512 ] || return 1
  case "$v" in sk-ant-*) ;; *) return 1 ;; esac
  case "$v" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
  printf '%s' "$v"
}

tok=""; src=""
if [ -n "${MEGAVIBE_OAUTH_TOKEN_FILE:-}" ]; then
  if [ -f "$MEGAVIBE_OAUTH_TOKEN_FILE" ]; then
    tok=$(normalize "$(head -c 1024 "$MEGAVIBE_OAUTH_TOKEN_FILE" 2>/dev/null | head -n 1)") && src="file" || tok=""
  fi
elif command -v security >/dev/null 2>&1; then
  for svc in ${MEGAVIBE_OAUTH_TOKEN_KEYCHAIN:-megavibe:CLAUDE_CODE_OAUTH_TOKEN armor:CLAUDE_CODE_OAUTH_TOKEN}; do
    raw=$(bounded 5 security find-generic-password -s "$svc" -w 2>/dev/null) || raw=""
    [ -n "$raw" ] || continue
    if tok=$(normalize "$raw"); then src="keychain"; break; fi
    tok=""
  done
fi
[ -n "$tok" ] || exit 1

echo "megavibe: the Claude login expires inside ${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-48} h (or is absent); this session uses the stored long-lived token ($src)" >&2
printf '%s\n' "$tok"
