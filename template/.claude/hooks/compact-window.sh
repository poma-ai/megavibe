#!/bin/bash
# Megavibe — where Claude Code's auto-compaction really happens.
#
#   compact-window.sh sources
#       One tab-separated line per auto-compact window that is set, highest
#       precedence first: kind (env | envblock | model | top), file, model,
#       raw value, tokens (a number, "auto" or "invalid"); "-" marks an empty field.
#   compact-window.sh effective [MODEL]
#       The same lines, reduced to those in force: every env and envblock line,
#       then the settings entries of the one file that decides for MODEL. An
#       alias ("opus") stands for the one per-model key of its family, or for a
#       model with no entry when no key of that family exists. With MODEL
#       unknown (empty, "default", or an alias matching several keys), every
#       entry of the first file setting a window is printed: any of them may
#       apply, so none may be overridden.
#   compact-window.sh model
#       The "model" the settings select (highest precedence first), if any.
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
#     settings file; a settings file's "env" block replaces the shell's value (it
#     wins over the shell), so a hook running under Claude Code sees the value
#     in force.
#   - --autocompact beats every settings file. The launcher passes the user's flag
#     value on as MEGAVIBE_AUTOCOMPACT_FLAG, since a hook cannot see Claude's argv.
#   - modelSettings.<model>.autoCompactWindow beats the top-level key in the same
#     file; across files the highest-precedence file that sets either decides
#     (managed, --settings, local, project, user). The launcher passes the user's
#     --settings value on as MEGAVIBE_SETTINGS_ARG (inline JSON or an absolute
#     path; with several, Claude Code uses the last). User settings live under
#     CLAUDE_CONFIG_DIR when it is set.
#   - Every window is capped at the model's context window; compaction runs about
#     33K tokens below it.
#   - Unset or "auto": the model's limit, except that current native 1M-context
#     models use a tuned window near 400K (Claude Code 2.1.334 and later, rolled
#     out gradually, and later in some sessions). That case is reported as
#     basis "auto" at 400K: early rather than late, and marked as an assumption.
#   - With MODEL unknown, the smallest window the deciding file sets is used
#     (early rather than late).
# Not visible here: server-delivered managed settings, managed-settings.d files.
set -uo pipefail
command -v jq >/dev/null 2>&1 || exit 1

AUTO_1M_WINDOW=400000

settings_files() {
  local managed="/etc/claude-code/managed-settings.json"
  [ "$(uname -s 2>/dev/null)" = Darwin ] && managed="/Library/Application Support/ClaudeCode/managed-settings.json"
  [ -n "${MEGAVIBE_MANAGED_SETTINGS_FILE:-}" ] && managed="$MEGAVIBE_MANAGED_SETTINGS_FILE"
  printf '%s\n' "$managed"
  [ -n "${MEGAVIBE_SETTINGS_ARG:-}" ] && printf '%s\n' --settings
  printf '%s\n' ".claude/settings.local.json" ".claude/settings.json" "${CLAUDE_CONFIG_DIR:-${HOME:-/nonexistent}/.claude}/settings.json"
}

# tokens: a number, "200k", "1M", "auto"; anything else is invalid. $flag: the
# --autocompact form, where a bare 100-1000 means thousands.
JQ_TOKENS='def tokens0($flag):
  if type == "number" then (if . >= 0 then floor else "invalid" end)
  elif type == "string" then
    (gsub("^\\s+|\\s+$"; "")) as $s
    | if ($s | ascii_downcase) == "auto" then "auto"
      elif ($s | test("^[0-9]+$")) then ($s | tonumber | if $flag and . >= 100 and . <= 1000 then . * 1000 else . end)
      elif ($s | test("^[0-9]+(\\.[0-9]+)?[kK]$")) then (($s[:-1] | tonumber) * 1000 | floor)
      elif ($s | test("^[0-9]+(\\.[0-9]+)?[mM]$")) then (($s[:-1] | tonumber) * 1000000 | floor)
      else "invalid" end
  else "invalid" end;
# Far above any context window; keeps shell arithmetic in range.
def tokens($flag): tokens0($flag) | if type == "number" and . > 1000000000 then 1000000000 else . end;
def tokens: tokens(false);'

sources() {
  local f
  if [ -n "${CLAUDE_CODE_AUTO_COMPACT_WINDOW+x}" ]; then
    jq -rn --arg v "$CLAUDE_CODE_AUTO_COMPACT_WINDOW" "$JQ_TOKENS"'
      ["env", "-", "-", $v, ($v | tokens | tostring)] | @tsv'
  fi
  local prog
  prog="$JQ_TOKENS"'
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
      end'
  while IFS= read -r f; do
    if [ "$f" = --settings ]; then
      case "$MEGAVIBE_SETTINGS_ARG" in
        *[![:space:]]*) ;;
        *) continue ;;
      esac
      if [[ "$MEGAVIBE_SETTINGS_ARG" =~ ^[[:space:]]*\{ ]]; then
        printf '%s' "$MEGAVIBE_SETTINGS_ARG" | jq -r --arg f --settings "$prog" 2>/dev/null || true
      elif [ -f "$MEGAVIBE_SETTINGS_ARG" ]; then
        jq -r --arg f "$MEGAVIBE_SETTINGS_ARG" "$prog" "$MEGAVIBE_SETTINGS_ARG" 2>/dev/null || true
      fi
      continue
    fi
    [ -f "$f" ] || continue
    jq -r --arg f "$f" "$prog" "$f" 2>/dev/null || true
  done < <(settings_files)
}

settings_model() {
  local f v
  while IFS= read -r f; do
    if [ "$f" = --settings ]; then
      if [[ "$MEGAVIBE_SETTINGS_ARG" =~ ^[[:space:]]*\{ ]]; then
        v=$(printf '%s' "$MEGAVIBE_SETTINGS_ARG" | jq -r 'objects | .model | strings' 2>/dev/null)
      else
        v=$(jq -r 'objects | .model | strings' "$MEGAVIBE_SETTINGS_ARG" 2>/dev/null)
      fi
    else
      [ -f "$f" ] || continue
      v=$(jq -r 'objects | .model | strings' "$f" 2>/dev/null)
    fi
    [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  done < <(settings_files)
  return 0
}

effective() {
  local model
  model=$(norm_model "${1:-}")
  sources | awk -F'\t' -v model="$model" '
    function norm(s) { s = tolower(s); sub(/\[1m\]$/, "", s); sub(/-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/, "", s); return s }
    { k[NR] = $1; f[NR] = $2; m[NR] = $3; l[NR] = $0
      if ($1 == "env" || $1 == "envblock") print }
    END {
      if (model == "default" || model == "best" || model == "opusplan") model = ""
      if (model != "" && model !~ /^claude-/) {
        # An alias: the one per-model key of its family; none means a model
        # without an entry; several means unknown.
        n = 0
        for (i = 1; i <= NR; i++) {
          if (k[i] != "model") continue
          c = norm(m[i])
          if ((index(c, "-" model "-") || substr(c, length(c) - length(model)) == "-" model) && !(c in seen)) { seen[c] = 1; n++; pick = c }
        }
        if (n == 1) model = pick; else if (n == 0) model = "claude-" model; else model = ""
      }
      known = (model != "")
      dec = ""
      for (i = 1; i <= NR; i++) {
        if (k[i] != "model" && k[i] != "top") continue
        if (!known || k[i] == "top" || norm(m[i]) == model) { dec = f[i]; break }
      }
      if (dec == "") exit
      hasm = 0
      for (i = 1; i <= NR; i++)
        if (f[i] == dec && k[i] == "model" && (!known || norm(m[i]) == model)) hasm = 1
      for (i = 1; i <= NR; i++) {
        if (f[i] != dec) continue
        if (k[i] == "model" && (!known || norm(m[i]) == model)) print l[i]
        else if (k[i] == "top" && (!known || !hasm)) print l[i]
      }
    }'
}

# Canonical model name for matching modelSettings keys: lower case, no [1m]
# tag, no date suffix.
norm_model() {
  printf '%s' "${1:-}" | tr 'A-Z' 'a-z' | sed -e 's/\[1m\]$//' -e 's/-[0-9]\{8\}$//'
}

window() {
  local ctx="${1:-}" model kind file m tok w="" basis="" where=""
  local fw="" fb="" fwhere="" minw="" minfile="" nnum=0 ctok="" cfile=""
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
    # The deciding file's entries; several only when the model is unknown, and
    # then the smallest number counts (early rather than late).
    case "$tok" in
      auto) [ -z "$ctok" ] && { ctok=auto; cfile=$file; } ;;
      ''|invalid|*[!0-9]*) ;;
      *) nnum=$((nnum + 1))
         if [ -z "$minw" ] || [ "$tok" -lt "$minw" ]; then
           minw=$tok; minfile="$file: autoCompactWindow"
           # The key is a project's text: keep it out of what hooks show the model.
           [ "$kind" = model ] && minfile="$file: modelSettings"
         fi ;;
    esac
  done < <(effective "$model")
  [ "$nnum" -gt 1 ] && minfile="$minfile (smallest window set; model unknown)"
  if [ -z "$basis" ] && [ "$fb" = flag ]; then
    w=$fw; basis=flag; where=$fwhere
  elif [ -z "$basis" ] && [ "$fb" = auto ]; then
    basis=auto; where=$fwhere
  elif [ -z "$basis" ] && [ -n "$minw" ]; then
    w=$minw; basis=settings; where=$minfile
  elif [ -z "$basis" ] && [ -n "$ctok" ]; then
    basis=auto; where="$cfile: autoCompactWindow auto"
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
  effective) effective "${2:-}" ;;
  model) settings_model ;;
  window) window "${2:-}" "${3:-}" ;;
  *) echo "usage: compact-window.sh sources | effective [model] | model | window <context-window-tokens> [model]" >&2; exit 2 ;;
esac
