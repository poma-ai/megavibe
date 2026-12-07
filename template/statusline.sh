#!/bin/bash

# Megavibe statusline — shows model + context usage percentage
# Installed to ~/.claude/statusline.sh by setup.sh
# Input: JSON on stdin from Claude Code (model, context_window, etc.)

INPUT=$(cat)

MODEL=$(echo "$INPUT" | jq -r '.model.display_name // "?"')
PCT=$(echo "$INPUT" | jq -r '.context_window.used_percentage // 0' | cut -d. -f1)

# Subscription usage history for scripts/usage-route.sh. rate_limits.{five_hour,
# seven_day}.{used_percentage,resets_at} is account-wide, present only for
# subscribers and only after the first API response. One row per change or per
# five minutes, a plain O_APPEND write (a row is far below PIPE_BUF). Every step
# is allowed to fail: the statusline must never block on this. claude-shape.json records which windows and fields
# Claude Code actually sent (key names only, never values), so a window it does not report is visible in one place.
RL_OUT=$(echo "$INPUT" | jq -r --argjson t "$(date +%s)" --arg sid "$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null | cut -c1-12)" '
  select(.rate_limits != null)
  | {t:$t, sid:$sid,
     fh:{p:.rate_limits.five_hour.used_percentage, r:.rate_limits.five_hour.resets_at},
     sd:{p:.rate_limits.seven_day.used_percentage, r:.rate_limits.seven_day.resets_at}} as $r
  | ([$r.fh.p, $r.sd.p, $r.fh.r, $r.sd.r, (.rate_limits | with_entries(.value |= (if type == "object" then (to_entries | map(select(.value != null) | .key)) else type end)) | tojson | gsub(" "; ""))] | @csv), ($r | tojson)' 2>/dev/null) || RL_OUT=""
if [ -n "$RL_OUT" ]; then
  RL_KEY=${RL_OUT%%$'\n'*}; RL_ROW=${RL_OUT#*$'\n'}
  RL_DIR="${MEGAVIBE_HOME:-$HOME/.megavibe}/usage"; RL_LAST="$RL_DIR/.claude-last"
  RL_NOW=$(date +%s); RL_PREV=""
  [ -f "$RL_LAST" ] && RL_PREV=$(cat "$RL_LAST" 2>/dev/null || true)   # -f: a FIFO planted here must not hang the statusline
  RL_PTS=${RL_PREV#* }
  case "$RL_PTS" in ''|*[!0-9]*) RL_PTS=0 ;; esac   # a damaged cache must not reach the arithmetic
  [ "${#RL_PTS}" -gt 12 ] && RL_PTS=0
  RL_PTS=$((10#$RL_PTS))                              # 08 is not an octal error
  case "$RL_NOW" in ''|*[!0-9]*) RL_NOW=0 ;; esac
  # A session whose own weekly reading is new or changed also writes a row, even when another session wrote the same
  # values a moment ago: a redemption mark records each session's last reading before it (usage-route.sh redeemed),
  # and a session missing from the history would count its stale old value as new after a credit.
  #
  # The same file drives the automatic redemption mark. Inside one session and one weekly window the account-wide
  # reading never falls, except when a reset credit is redeemed; the file keeps the reset time, the value, and whether
  # the value was only carried over from the previous window at a reset. A fall of 5 points or more from a value this
  # session read under the same reset time records the mark `megavibe usage redeemed` would, with this reading's time.
  # Several sessions seeing one credit write several marks; the router counts marks within two hours as one. A fresh
  # session has no earlier value and never writes one. MEGAVIBE_AUTO_REDEEM=0 turns the mark off.
  SD_NEW=0; SD_F=""; SD_CUR=""; SD_FALL=""
  SD_AT=$(printf '%s' "$RL_ROW" | jq -r '[.t, .sid, .sd.p, (.sd.r | if type == "number" and . > 100000000000 then (. / 1000 | floor) else . end)] | map(tostring) | join(" ")' 2>/dev/null) || SD_AT=""
  read -r SD_T SD_SID SD_P SD_R <<<"$SD_AT"
  if [[ "${SD_T:-}" =~ ^[0-9]{1,12}$ ]] && [[ "${SD_SID:-}" =~ ^[A-Za-z0-9-]{1,64}$ ]] && [[ "${SD_P:-}" =~ ^[0-9]{1,4}(\.[0-9]+)?$ ]] && [[ "${SD_R:-}" =~ ^[0-9]{1,12}$ ]]; then
    SD_F="$RL_DIR/.sd-last.$SD_SID"; SD_OLD=""
    [ -f "$SD_F" ] && SD_OLD=$(head -c 200 "$SD_F" 2>/dev/null || true)
    read -r O_R O_P O_C <<<"$SD_OLD"
    # A session's first reading, and its first under a new reset time, may be a cached old value (a resumed session, a
    # window opening): it is not trusted as a level to fall from until the value changes under the same reset time.
    SD_C=1
    if [[ "${O_R:-}" =~ ^[0-9]{1,12}$ ]] && [[ "${O_P:-}" =~ ^[0-9]{1,4}(\.[0-9]+)?$ ]] \
       && [ "$(( SD_R > O_R ? SD_R - O_R : O_R - SD_R ))" -le 180 ]; then   # the same weekly window
      [ "${O_C:-1}" = 0 ] && awk -v a="$SD_P" -v o="$O_P" 'BEGIN { exit !(a <= o - 5) }' && SD_FALL=1
      SD_C=0; awk -v a="$SD_P" -v o="$O_P" 'BEGIN { exit !(a == o) }' && SD_C="${O_C:-1}"   # an unchanged value keeps its flag
      # any decline from an untrusted value keeps it untrusted: account use only rises except at a credit, so a lower
      # reading from a session not yet trusted may still be an old level, and a fall from it records nothing
      [ "${O_C:-1}" != 0 ] && awk -v a="$SD_P" -v o="$O_P" 'BEGIN { exit !(a < o) }' && SD_C=1
    fi
    SD_CUR="$SD_R $SD_P $SD_C"
    [ "$(printf '%s' "$SD_OLD" | cut -d' ' -f1-2)" = "$SD_R $SD_P" ] || SD_NEW=1
  fi
  if [ "${RL_PREV%% *}" != "$RL_KEY" ] || [ "$((RL_NOW - RL_PTS))" -ge 300 ] || [ "$SD_NEW" = 1 ]; then
    mkdir -p "$RL_DIR" 2>/dev/null \
      && { [ ! -e "$RL_DIR/claude.jsonl" ] || [ -f "$RL_DIR/claude.jsonl" ]; } \
      && printf '%s\n' "$RL_ROW" >> "$RL_DIR/claude.jsonl" 2>/dev/null \
      && { [ ! -e "$RL_DIR/.claude-shape.$$" ] && { [ ! -e "$RL_DIR/claude-shape.json" ] || [ -f "$RL_DIR/claude-shape.json" ]; } \
           && echo "$INPUT" | jq -c '.rate_limits | with_entries(.value |= (if type == "object" then (to_entries | map(select(.value != null) | .key)) else type end))' > "$RL_DIR/.claude-shape.$$" 2>/dev/null \
           && mv -f "$RL_DIR/.claude-shape.$$" "$RL_DIR/claude-shape.json" 2>/dev/null; true; } \
      && printf '%s %s\n' "$RL_KEY" "$RL_NOW" > "$RL_LAST.$$" 2>/dev/null \
      && mv -f "$RL_LAST.$$" "$RL_LAST" 2>/dev/null || true
    if [ "$SD_NEW" = 1 ] && [ -n "$SD_F" ]; then
      { printf '%s\n' "$SD_CUR" > "$SD_F.$$" && mv -f "$SD_F.$$" "$SD_F"; } 2>/dev/null || rm -f "$SD_F.$$" 2>/dev/null
      if [ -n "$SD_FALL" ] && [ "${MEGAVIBE_AUTO_REDEEM:-1}" != 0 ]; then
        SD_RT="${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/usage-route.sh"
        # A fall that another session already settled at the new level shows is no news: this session was showing an old
        # level and has caught up. Settled means its last two readings (the newer one from the last 15 minutes, both from
        # the last two hours) are at most 2 points above the new value; a session that has only just fallen there, or has
        # read once, proves nothing, so the first session to see a credit always records it.
        # the history must be a readable regular file (a FIFO would block the status line) that tail could read
        SD_HIST=""; SD_SKIP=""
        [ -f "$RL_DIR/claude.jsonl" ] && [ -r "$RL_DIR/claude.jsonl" ] && SD_HIST=$(tail -n 2000 "$RL_DIR/claude.jsonl" 2>/dev/null) || SD_HIST=""
        [ -n "$SD_HIST" ] && SD_SKIP=$(printf '%s\n' "$SD_HIST" | jq -rR --arg sid "$SD_SID" --argjson t "$SD_T" --argjson r "$SD_R" --argjson p "$SD_P" \
          '[inputs | fromjson? // empty | select(type == "object" and (.sid | type) == "string" and .sid != $sid and (.t | type) == "number" and .t >= $t - 7200 and .t <= $t
            and (.sd.p | type) == "number" and ((.sd.r // 0) | type) == "number" and (((.sd.r // 0) | if . > 100000000000 then . / 1000 else . end) - $r | fabs) <= 180)]
           | group_by(.sid) | map(sort_by(.t) | .[-2:]) | map(select(length == 2 and all(.[]; .sd.p <= $p + 2) and (last | .t) >= $t - 900))
           | if length > 0 then 1 else 0 end' -n 2>/dev/null | head -n 1)
        # A scan that answered nothing (jq failed) is taken as "settled": a missed mark leaves the manual command, a false one
        # would discount real use. Bounded: the status line never waits on the router; a mark that could not be written
        # leaves the previous reading in place, so the next refresh sees the fall again and retries
        if [ "$SD_SKIP" = 0 ] && [ -f "$SD_RT" ] \
           && ! (MEGAVIBE_ROUTER_PROVIDER=claude MEGAVIBE_NOW="$SD_T" perl -e 'alarm 5; exec @ARGV or exit 127' bash "$SD_RT" redeemed "$SD_T") >/dev/null 2>&1; then
          { printf '%s\n' "$SD_OLD" > "$SD_F.$$" && mv -f "$SD_F.$$" "$SD_F"; } 2>/dev/null || rm -f "$SD_F.$$" 2>/dev/null
        fi
      fi
      # the files of ended sessions: a few at a time, older than a week and a day
      find "$RL_DIR" -maxdepth 1 -type f -name '.sd-last.*' -mtime +8 2>/dev/null | head -n 5 | while IFS= read -r SD_X; do rm -f -- "$SD_X"; done
    fi
  fi
fi

# Session state for other processes (a coordinator, `megavibe sessions`): the model, effort and context use this
# session runs with, which nothing outside the session can read otherwise. One small file per session under
# ~/.megavibe/sessions-state/, replaced atomically when a field changes or the last write is a minute old (t says
# when the status line last refreshed; a file not refreshed for 10 minutes is unknown, not idle). Nothing outside
# ~/.megavibe is written; MEGAVIBE_SESSION_STATE=0 turns it off. Every step may fail without effect.
if [ "${MEGAVIBE_SESSION_STATE:-1}" != 0 ]; then
  SS_DIR="${MEGAVIBE_HOME:-$HOME/.megavibe}/sessions-state"
  SS_NOW=$(date +%s)
  SS_JSON=$(echo "$INPUT" | jq -c --arg pid "$PPID" --arg cwd "$PWD" '
    select((.session_id | type) == "string" and (.session_id | test("^[A-Za-z0-9-]{1,64}$")))
    | {sid: .session_id, pid: ($pid | tonumber? // null), cwd: $cwd,
       model: (.model.id // null), effort: (.effort.level // null),
       context_pct: (.context_window.used_percentage // null)}' 2>/dev/null)
  if [ -n "$SS_JSON" ]; then
    SS_FILE="$SS_DIR/$(echo "$SS_JSON" | jq -r .sid).json"
    SS_OLD=$(jq -c 'del(.t)' "$SS_FILE" 2>/dev/null)
    SS_T=$(jq -r '.t // 0' "$SS_FILE" 2>/dev/null)
    if [ "$SS_OLD" != "$SS_JSON" ] || [ $((SS_NOW - ${SS_T:-0})) -ge 60 ] 2>/dev/null; then
      ( umask 077; mkdir -p "$SS_DIR" 2>/dev/null \
        && echo "$SS_JSON" | jq -c --argjson t "$SS_NOW" '. + {t: $t}' > "$SS_FILE.$$" 2>/dev/null \
        && mv -f "$SS_FILE.$$" "$SS_FILE" 2>/dev/null ) || rm -f "$SS_FILE.$$" 2>/dev/null
    fi
  fi
fi

# Cache the real context_window_size for PostToolUse hooks (which can't see
# this stdin). One write per change; reused by log-tool-event.sh tier math.
WARN=""
if [ -d ".agent" ]; then
  SID=$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null | cut -c1-12)
  CTX_SIZE=$(echo "$INPUT" | jq -r '.context_window.context_window_size // 0' 2>/dev/null)
  if [ -n "$SID" ] && [ "${CTX_SIZE:-0}" -gt 0 ] 2>/dev/null; then
    CTX_FILE=".agent/LOGS/.ctx-size.${SID}"
    if [ ! -f "$CTX_FILE" ] || [ "$(cat "$CTX_FILE" 2>/dev/null)" != "$CTX_SIZE" ]; then
      mkdir -p .agent/LOGS 2>/dev/null
      echo "$CTX_SIZE" > "$CTX_FILE" 2>/dev/null
    fi
  fi
  # The model id too: compact-window.sh matches it to a window saved per model.
  MODEL_ID=$(echo "$INPUT" | jq -r '.model.id // ""' 2>/dev/null)
  if [ -n "$SID" ] && [ -n "$MODEL_ID" ]; then
    MODEL_FILE=".agent/LOGS/.model-id.${SID}"
    if [ "$(cat "$MODEL_FILE" 2>/dev/null)" != "$MODEL_ID" ]; then
      mkdir -p .agent/LOGS 2>/dev/null
      echo "$MODEL_ID" > "$MODEL_FILE" 2>/dev/null
    fi
  fi

  # Autosave health: the context-watcher daemon keeps .agent/ fresh between
  # turns. If it SHOULD be running (not opted out, prereqs present) but its
  # tmux session is gone, say so in plain language — a bare % tells you nothing
  # if you don't know the daemon exists or that it can die.
  #
  # Startup grace: the watcher is spawned at SessionStart but often loses a
  # transcript race; revive-watcher.sh heals it on the FIRST tool call. So a
  # fresh session shows the daemon down until then. Don't cry wolf during that
  # window — record first-seen time per session and only warn once the session
  # is old enough (45s) that the watcher genuinely should be up. A persistent
  # warning past that means autosave is really down.
  if [ -n "$SID" ] \
     && [ "${MEGAVIBE_WATCHER:-1}" != "0" ] \
     && command -v tmux >/dev/null 2>&1 \
     && [ -x "$HOME/.megavibe/scripts/context-watcher.py" ] \
     && ! tmux has-session -t "mvw-${SID}" 2>/dev/null; then
    SEEN_FILE=".agent/LOGS/.statusline-seen.${SID}"
    NOW=$(date +%s 2>/dev/null || echo 0)
    FIRST="$NOW"
    if [ -f "$SEEN_FILE" ]; then
      FIRST=$(cat "$SEEN_FILE" 2>/dev/null || echo "$NOW")
    else
      mkdir -p .agent/LOGS 2>/dev/null
      echo "$NOW" > "$SEEN_FILE" 2>/dev/null
    fi
    if [ "$((NOW - FIRST))" -ge 45 ] 2>/dev/null; then
      WARN=' \033[0;31m⚠ autosave off\033[0m'
    fi
  fi
fi

# Percent of the point where this session auto-compacts, not of the context
# window: Claude Code's used_percentage counts against the full window, and its
# own "auto" window compacts a 1M model near 400K (about 37% of the window).
# compact-window.sh gives the window in force; compaction runs about 33K below
# it. When that window is below the context window, the point is shown (→367K),
# with "?" when it is an assumption (Claude Code's auto window cannot be read).
POINT_LABEL=""
# Only megavibe's installed copy: the status line runs in every directory, and
# a script inside a project must not run outside Claude Code's trust prompt.
CW_HELPER="${MEGAVIBE_HOME:-$HOME/.megavibe}/template/.claude/hooks/compact-window.sh"
CW_CTX=$(echo "$INPUT" | jq -r '.context_window.context_window_size // 0' 2>/dev/null)
CW_TOK=$(echo "$INPUT" | jq -r '(.context_window.current_usage // {}) | ((.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0))' 2>/dev/null)
case "$CW_CTX" in ''|*[!0-9]*) CW_CTX=0 ;; esac
case "$CW_TOK" in ''|*[!0-9]*) CW_TOK=0 ;; esac
if [ -f "$CW_HELPER" ] && [ "$CW_CTX" -gt 0 ] && [ "$CW_TOK" -gt 0 ]; then
  CW_INFO=$(bash "$CW_HELPER" window "$CW_CTX" "$(echo "$INPUT" | jq -r '.model.id // ""' 2>/dev/null)" 2>/dev/null) || CW_INFO=""
  CW_WIN=${CW_INFO%%$'\t'*}
  CW_BASIS=$(printf '%s' "$CW_INFO" | cut -f2)
  case "$CW_WIN" in ''|*[!0-9]*) CW_WIN=0 ;; esac
  if [ "$CW_WIN" -gt 0 ]; then
    CW_POINT=$(( CW_WIN - 33000 ))
    [ "$CW_POINT" -lt 50000 ] && CW_POINT=50000
    PCT=$(( CW_TOK * 100 / CW_POINT ))
    if [ "$CW_WIN" -lt "$CW_CTX" ]; then
      POINT_LABEL=" →$(( CW_POINT / 1000 ))K"
      [ "$CW_BASIS" = auto ] && POINT_LABEL="${POINT_LABEL}?"
    fi
  fi
fi
case "$PCT" in ''|*[!0-9]*) PCT=0 ;; esac
BAR_PCT=$PCT
[ "$BAR_PCT" -gt 100 ] && BAR_PCT=100

BAR_WIDTH=10
FILLED=$((BAR_PCT * BAR_WIDTH / 100))
EMPTY=$((BAR_WIDTH - FILLED))

BAR=""
[ "$FILLED" -gt 0 ] && BAR=$(printf "%${FILLED}s" | tr ' ' '▓')
[ "$EMPTY" -gt 0 ] && BAR="${BAR}$(printf "%${EMPTY}s" | tr ' ' '░')"

# Color the percentage: green < 60, yellow 60-80, red > 80
if [ "$PCT" -gt 80 ]; then
  COLOR='\033[0;31m'
elif [ "$PCT" -gt 60 ]; then
  COLOR='\033[0;33m'
else
  COLOR='\033[0;32m'
fi
RESET='\033[0m'

echo -e "${MODEL} ${BAR} ${COLOR}${PCT}%${RESET}${POINT_LABEL}${WARN}"
