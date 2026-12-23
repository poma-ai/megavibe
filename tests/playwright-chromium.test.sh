#!/bin/bash
# Playwright registration in setup.sh, with a stub claude CLI and an isolated config.
# Assertions are evaluated by check; lifted functions read fixture variables.
# shellcheck disable=SC2016,SC2034,SC1091
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/playwright-chromium.XXXXXX")
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/config"
mkdir -p "$HOME" "$MEGAVIBE_HOME" "$CLAUDE_CONFIG_DIR" "$T/project"
CONFIG="$CLAUDE_CONFIG_DIR/.claude.json"; PROJECT="$T/project/.mcp.json"; CALLS="$T/calls"
OTHER=""; HEALTH='✓ Connected'; REFUSE=""; LOCAL=""     # LOCAL: a local-scope entry of $HOME
# CONFIG holds the user scope; PROJECT is visible only from its directory, where it shadows.
entry() { jq -cS '.mcpServers.playwright // empty' "$CONFIG"; }
put() { jq -n --argjson e "$1" '{mcpServers: {playwright: $e}}' > "$CONFIG"; }
drop() { jq 'del(.mcpServers.playwright)' "$1" > "$T/tmp.json" && cat "$T/tmp.json" > "$1"; }
claude() {
  local seen="$CONFIG" line=""
  [ "$PWD" = "$T/project" ] && [ -f "$PROJECT" ] && seen="$PROJECT"
  printf '%s\n' "$*" >> "$CALLS"
  [ ! -f "$seen" ] || line=$(jq -r '.mcpServers.playwright // empty | [.command, .args[]?] | join(" ")' "$seen" 2>/dev/null) || line=""
  if [ -n "$LOCAL" ] && [ "$PWD" = "$HOME" ]; then line=$LOCAL; seen="$T/setup.sh"; fi
  case "$1 $2" in
    'mcp list')
      [ -z "$OTHER" ] || printf '%s\n' "$OTHER"
      [ -z "$line" ] || printf 'playwright: %s - %s\n' "$line" "$HEALTH" ;;
    'mcp get')   # known when listed; a file this test cannot parse may hold one
      [ -n "$line" ] || { [ -s "$seen" ] && ! jq -e . "$seen" >/dev/null 2>&1; } || return 1
      printf '  Args: %s\n' "${line#* }" ;;
    'mcp remove')
      if [ "${4:-}" = -s ]; then drop "$CONFIG"; else drop "$seen"; fi ;;
    'mcp add-json')
      [ "$3 $4 $5" = '--scope user playwright' ] && [ -z "$(entry)" ] || return 1
      case "$6" in *"${REFUSE:-no such text}"*) return 1 ;; esac
      put "$6" ;;
    'mcp add')
      [ -z "$(entry 2>/dev/null)" ] || return 1
      while [ "$1" != -- ]; do shift; done
      shift
      put "$(jq -cn '{type: "stdio", command: $ARGS.positional[0], args: $ARGS.positional[1:], env: {}}' --args -- "$@")" ;;
    *) return 1 ;;
  esac
}
npx() { printf 'npx %s [in %s]\n' "$*" "$PWD" >> "$CALLS"; }
ok() { :; }; skip() { :; }; warn() { printf '%s\n' "$*"; }
# Lift the real functions without running machine setup.
for name in mcp_health ensure_mcp register_playwright_mcp; do
  sed -n "/^$name() [({]\$/,/^[)}]\$/p" "$REPO/setup.sh" >> "$T/setup.sh"
done
source "$T/setup.sh"
INSTALL="npx -y @playwright/mcp@latest install-browser chromium [in $HOME]"
register() { : > "$CALLS"; (cd "$T/project" && register_playwright_mcp > "$T/output"); }
untouched() { ! grep -Eq '^mcp (add|remove)' "$CALLS"; }
server() { jq -cnS '{type: "stdio", command: "npx", args: $ARGS.positional, env: {}}' --args -- -y @playwright/mcp@latest "$@"; }
WANT=$(server --headless --browser chromium)

register
check 'no entry and no config: registered with headless Chromium' '[ "$(entry)" = "$WANT" ]'
check "the server's own command installs the browser, outside the project" 'grep -qxF "$INSTALL" "$CALLS"'
register
check 'a current entry is left alone' 'untouched && grep -qxF "$INSTALL" "$CALLS"'

put "$(server)"
register
check 'a bare entry gains --headless and the browser' '[ "$(entry)" = "$WANT" ]'
put "$(server --no-sandbox --headless)"
register
check 'legacy --no-sandbox is dropped' '[ "$(entry)" = "$WANT" ]'
for flag in --isolated --caps=a,b; do
  put "$(server "$flag")"
  register
  check "an added argument survives: $flag" '[ "$(entry)" = "$(server "$flag" --headless --browser chromium)" ]'
done
put "$(server --user-data-dir '/a dir/with space' --headless)"
register
check 'a value with spaces stays one argument' '[ "$(entry)" = "$(server --user-data-dir "/a dir/with space" --headless --browser chromium)" ]'
put '{"type":"stdio","command":"/opt/bin/npx","args":["@playwright/mcp","--headless"],"env":{"TOKEN_FILE":"/a b"},"timeout":5}'
OTHER='plugin:playwright:playwright: npx @playwright/mcp@latest - ✓ Connected'
register
kept=$(jq -cnS '{type: "stdio", command: "/opt/bin/npx", args: ["@playwright/mcp", "--headless", "--browser", "chromium"], env: {TOKEN_FILE: "/a b"}, timeout: 5}')
check 'command, environment and other fields survive, another server or not' '[ "$(entry)" = "$kept" ]'
OTHER=""

HEALTH='✗ Failed to connect'
for own in '--browser firefox' '--browser=chrome' '--executable-path /opt/browser' '--cdp-endpoint=http://localhost:9222' \
  '--config pw.json' '--extension'; do
  # shellcheck disable=SC2086
  put "$(server $own)"; before=$(entry)
  register
  check "left alone while not connected: $own" 'untouched && [ "$(entry)" = "$before" ]'
done
for other in '{"type":"stdio","command":"/usr/local/bin/my-wrapper","args":[],"env":{}}' '{"type":"http","url":"http://localhost:8931/mcp"}'; do
  put "$other"; before=$(entry)
  register
  check "not an @playwright/mcp entry: $other" 'untouched && [ "$(entry)" = "$before" ]'
done
HEALTH='✓ Connected'
for own in '{"command":"npx","args":["-y","@playwright/mcp@0.0.40","--headless"]}' \
  '{"command":"npx","args":["@playwright/mcp@latest"],"env":{"PLAYWRIGHT_MCP_BROWSER":"firefox"}}' \
  '{"command":"npx","args":["@playwright/mcp@latest"],"env":{"PLAYWRIGHT_MCP_CONFIG":"/x.json"}}' \
  '{"command":"npx","args":["@playwright/mcp@latest"],"env":{"PLAYWRIGHT_MCP_HEADLESS":"false"}}' \
  '{"command":"npx","args":["@playwright/mcp@latest"],"env":{"PLAYWRIGHT_MCP_EXTENSION":"true"}}' \
  '{"command":"npx","args":["@playwright/mcp@latest"],"env":{"PLAYWRIGHT_BROWSERS_PATH":"/custom"}}'; do
  put "$own"; before=$(entry)
  register
  check "a pinned server, or one configured by environment, is left alone: $own" 'untouched && [ "$(entry)" = "$before" ]'
done
printf '{}\n' > "$CONFIG"; LOCAL='npx @playwright/mcp@latest'; HEALTH='✗ Failed to connect'
register
check 'a local-scope entry of the home folder is left alone' 'untouched && [ -z "$(entry)" ]'
LOCAL=""; HEALTH='✓ Connected'

put "$(server --isolated)"; before=$(entry); REFUSE='"chromium"'
register
check 'a failed re-registration restores the old entry' '[ "$(entry)" = "$before" ] && grep -q "previous registration restored" "$T/output"'
REFUSE='playwright'
register
check 'if the restore fails too, the old entry is saved' '[ "$(jq -cS . "$MEGAVIBE_HOME/playwright-mcp.removed.json")" = "$before" ]'
REFUSE=""

for broken in 'not json' 'no jq'; do
  put "$(server)"; [ "$broken" = 'no jq' ] || printf 'not json\n' > "$CONFIG"
  cp "$CONFIG" "$T/before"
  [ "$broken" != 'no jq' ] || jq() { return 127; }
  register
  unset -f jq
  check "$broken: the existing registration is left alone" 'untouched && cmp -s "$CONFIG" "$T/before"'
done

printf '{"mcpServers":{"playwright":{"command":"npx","args":["@playwright/mcp"]}}}\n' > "$PROJECT"
cp "$PROJECT" "$T/before"
for user in "$WANT" "$(server)"; do
  put "$user"
  register
  check "a project's registration is untouched" 'cmp -s "$PROJECT" "$T/before" && [ "$(entry)" = "$WANT" ]'
done
printf '{}\n' > "$CONFIG"; HEALTH='✗ Failed to connect'
register
check "without a user entry, a project's registration is untouched" 'cmp -s "$PROJECT" "$T/before" && [ "$(entry)" = "$WANT" ]'
printf 'playwright-chromium tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
