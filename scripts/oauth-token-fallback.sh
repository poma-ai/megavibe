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
#     with a 5 s bound. A "b64:" prefix is decoded. The value must look like a token
#     (sk-ant-, no whitespace); anything else is ignored.
# The token is never written to a file or logged; the one-line notice on stderr names only the source.
set -uo pipefail

[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && exit 1
[ "${MEGAVIBE_OAUTH_TOKEN_FALLBACK:-1}" = 0 ] && exit 1
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

bash "$HERE/claude-auth-check.sh" "${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-48}" --quiet >/dev/null 2>&1
[ "$?" = 1 ] || exit 1

tok=""; src=""
if [ -n "${MEGAVIBE_OAUTH_TOKEN_FILE:-}" ]; then
  [ -f "$MEGAVIBE_OAUTH_TOKEN_FILE" ] && tok=$(head -n 1 "$MEGAVIBE_OAUTH_TOKEN_FILE" 2>/dev/null) && src="file"
elif command -v security >/dev/null 2>&1; then
  for svc in ${MEGAVIBE_OAUTH_TOKEN_KEYCHAIN:-megavibe:CLAUDE_CODE_OAUTH_TOKEN armor:CLAUDE_CODE_OAUTH_TOKEN}; do
    if command -v perl >/dev/null 2>&1; then
      tok=$(perl -e 'alarm 5; exec @ARGV' security find-generic-password -s "$svc" -w 2>/dev/null) || tok=""
    else
      tok=$(security find-generic-password -s "$svc" -w 2>/dev/null) || tok=""
    fi
    [ -n "$tok" ] && { src="keychain"; break; }
  done
fi
[ -n "$tok" ] || exit 1
case "$tok" in b64:*) tok=$(printf '%s' "${tok#b64:}" | base64 -d 2>/dev/null | tr -d '\r\n') ;; esac
case "$tok" in sk-ant-*) ;; *) exit 1 ;; esac
case "$tok" in *[[:space:]]*) exit 1 ;; esac

echo "megavibe: the Claude login expires inside ${MEGAVIBE_OAUTH_TOKEN_FALLBACK_HOURS:-48} h; this session uses the stored long-lived token ($src)" >&2
printf '%s\n' "$tok"
