#!/bin/bash
# Megavibe — where Claude Code's auto-compaction really happens.
#
#   compact-window.sh sources
#       One tab-separated line per auto-compact window that is set, highest
#       precedence first: kind (env | envblock | model | top), file, model,
#       raw value, tokens (a number, "auto" or "invalid"); "-" marks an empty field.
#   compact-window.sh window CTX [MODEL]
#       The window a session with a CTX-token context window on MODEL uses, as
#       "tokens<TAB>basis<TAB>where": basis is env, flag, settings, full (known)
#       or auto (assumed: Claude Code's tuned window cannot be read from outside).
#
# Not a registered hook. The launcher calls `sources` to find a window the user
# set; log-tool-event.sh, compaction-autopilot.sh and the status line call
# `window` so their percentages relate to the point where compaction happens.
#
# Claude Code's rules, from its documentation (model-config "Context window and
# auto-compaction"; settings-reference `autoCompactWindow`, `modelSettings`):
#   - CLAUDE_CODE_AUTO_COMPACT_WINDOW beats --autocompact, /autocompact and every
#     settings file; a settings file's "env" block replaces the shell's value, so a
#     hook running under Claude Code sees the value in force.
#   - --autocompact beats every settings file. The launcher passes the user's flag
#     value on as MEGAVIBE_AUTOCOMPACT_FLAG, since a hook cannot see Claude's argv.
#   - modelSettings.<model>.autoCompactWindow beats the top-level key in the same
#     file; across files the highest-precedence file that sets either decides
#     (managed, local, project, user).
#   - Every window is capped at the model's context window; compaction runs about
#     33K tokens below it.
#   - Unset or "auto": the model's limit, except that current native 1M-context
#     models use a tuned window near 400K (Claude Code 2.1.334 and later, rolled
#     out gradually, and later in some sessions). That case is reported as
#     basis "auto" at 400K: early rather than late, and marked as an assumption.
#   - With MODEL unknown, the smallest window any model entry sets is used.
# Not visible here: server-delivered managed settings, managed-settings.d files.
set -uo pipefail
command -v jq >/dev/null 2>&1 || exit 1

AUTO_1M_WINDOW=400000

settings_files() {
  local managed="/etc/claude-code/managed-settings.json"
  [ "$(uname -s 2>/dev/null)" = Darwin ] && managed="/Library/Application Support/ClaudeCode/managed-settings.json"
  [ -n "${MEGAVIBE_MANAGED_SETTINGS_FILE:-}" ] && managed="$MEGAVIBE_MANAGED_SETTINGS_FILE"
  printf '%s\n' "$managed" ".claude/settings.local.json" ".claude/settings.json" "${HOME:-/nonexistent}/.claude/settings.json"
}

# tokens: a number, "200k", "1M", "auto"; anything else is invalid. $flag: the
# --autocompact form, where a bare 100-1000 means thousands.
JQ_TOKENS='def tokens($flag):
  if type == "number" then (if . >= 0 then floor else "invalid" end)
  elif type == "string" then
    (gsub("^\\s+|\\s+$"; "")) as $s
    | if ($s | ascii_downcase) == "auto" then "auto"
      elif ($s | test("^[0-9]+$")) then ($s | tonumber | if $flag and . >= 100 and . <= 1000 then . * 1000 else . end)
      elif ($s | test("^[0-9]+(\\.[0-9]+)?[kK]$")) then (($s[:-1] | tonumber) * 1000 | floor)
      elif ($s | test("^[0-9]+(\\.[0-9]+)?[mM]$")) then (($s[:-1] | tonumber) * 1000000 | floor)
      else "invalid" end
  else "invalid" end;
def tokens: tokens(false);'

sources() {
  local f
  if [ -n "${CLAUDE_CODE_AUTO_COMPACT_WINDOW+x}" ]; then
    jq -rn --arg v "$CLAUDE_CODE_AUTO_COMPACT_WINDOW" "$JQ_TOKENS"'
      ["env", "-", "-", $v, ($v | tokens | tostring)] | @tsv'
  fi
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    jq -r --arg f "$f" "$JQ_TOKENS"'
      if type != "object" then empty else
        ( (.env // {}) | objects | select(has("CLAUDE_CODE_AUTO_COMPACT_WINDOW"))
          | .CLAUDE_CODE_AUTO_COMPACT_WINDOW as $v
          | ["envblock", $f, "-", ($v | tostring), ($v | tokens | tostring)] ),
        ( (.modelSettings // {}) | objects | to_entries[]
          | select((.value | type) == "object" and (.value | has("autoCompactWindow")))
          | .key as $m | .value.autoCompactWindow as $v
          | ["model", $f, $m, ($v | tostring), ($v | tokens | tostring)] ),
        ( select(has("autoCompactWindow")) | .autoCompactWindow as $v
          | ["top", $f, "-", ($v | tostring), ($v | tokens | tostring)] )
        | @tsv
      end' "$f" 2>/dev/null || true
  done < <(settings_files)
}

# Canonical model name for matching modelSettings keys: lower case, no [1m]
# tag, no date suffix.
norm_model() {
  printf '%s' "${1:-}" | tr 'A-Z' 'a-z' | sed -e 's/\[1m\]$//' -e 's/-[0-9]\{8\}$//'
}

window() {
  local ctx="${1:-}" model kind file m tok w="" basis="" where=""
  local fw="" fb="" fwhere="" minw="" minfile="" ctok="" cfile="" ckey=""
  case "$ctx" in ''|*[!0-9]*) exit 1 ;; esac
  [ "$ctx" -gt 0 ] || exit 1
  model=$(norm_model "${2:-}")
  if [ -n "${MEGAVIBE_AUTOCOMPACT_FLAG:-}" ]; then
    tok=$(jq -rn --arg v "$MEGAVIBE_AUTOCOMPACT_FLAG" "$JQ_TOKENS"'$v | tokens(true) | tostring')
    case "$tok" in
      auto) fb=auto; fwhere="--autocompact auto" ;;
      ''|invalid|*[!0-9]*) ;;
      *) fw=$tok; fb=flag; fwhere="--autocompact $MEGAVIBE_AUTOCOMPACT_FLAG" ;;
    esac
  fi
  while IFS=$'\t' read -r kind file m _ tok; do
    if [ "$kind" = env ]; then
      case "$tok" in ''|invalid|auto|*[!0-9]*) continue ;; esac
      w=$tok; basis=env; where="CLAUDE_CODE_AUTO_COMPACT_WINDOW"; break
    fi
    # envblock: already in the process environment under Claude Code.
    [ "$kind" = envblock ] && continue
    [ -n "$fb" ] && continue
    [ "$tok" = invalid ] && continue
    if [ -z "$model" ]; then
      # Model unknown: the smallest number any file sets, else the first "auto".
      if [ "$tok" = auto ]; then
        [ -z "$ctok" ] && { ctok=auto; cfile=$file; ckey=autoCompactWindow; }
      elif [ -z "$minw" ] || [ "$tok" -lt "$minw" ]; then
        minw=$tok; minfile="$file: autoCompactWindow"
        # The key is a project's text: keep it out of what hooks show the model.
        [ "$kind" = model ] && minfile="$file: modelSettings (smallest window set; model unknown)"
      fi
      continue
    fi
    # The highest-precedence file that sets a window for this model decides.
    [ -n "$cfile" ] && [ "$file" != "$cfile" ] && continue
    if [ "$kind" = model ]; then
      [ "$(norm_model "$m")" = "$model" ] || continue
      ctok=$tok; cfile=$file; ckey="modelSettings.$m.autoCompactWindow"
    elif [ -z "$ctok" ]; then
      ctok=$tok; cfile=$file; ckey=autoCompactWindow
    fi
  done < <(sources)
  if [ -z "$basis" ] && [ "$fb" = flag ]; then
    w=$fw; basis=flag; where=$fwhere
  elif [ -z "$basis" ] && [ "$fb" = auto ]; then
    basis=auto; where=$fwhere
  elif [ -z "$basis" ] && [ -n "$minw" ]; then
    w=$minw; basis=settings; where=$minfile
  elif [ -z "$basis" ] && [ -n "$ctok" ]; then
    where="$cfile: $ckey"
    if [ "$ctok" = auto ]; then basis=auto; else w=$ctok; basis=settings; fi
  fi
  if [ -z "$basis" ] || [ "$basis" = auto ]; then
    [ -n "$where" ] || where="Claude Code's default"
    if [ "$ctx" -ge 1000000 ]; then w=$AUTO_1M_WINDOW; basis=auto; else w=$ctx; basis=full; fi
  fi
  [ "$w" -lt 100000 ] && w=100000     # Claude Code's minimum
  [ "$w" -gt "$ctx" ] && w=$ctx
  local tilde='~'
  [ -n "${HOME:-}" ] && where=${where/#"$HOME"/$tilde}
  printf '%s\t%s\t%s\n' "$w" "$basis" "$where"
}

case "${1:-}" in
  sources) sources ;;
  window) window "${2:-}" "${3:-}" ;;
  *) echo "usage: compact-window.sh sources | window <context-window-tokens> [model]" >&2; exit 2 ;;
esac
