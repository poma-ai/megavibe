#!/bin/bash
# Trash sizing never blocks by timeout; the empty script is refused before its prompt
# when nobody is attending.
# Scratch HOME only; fake df/du; nothing outside $T is touched.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/trash-gate.XXXXXX")
trap 'rc=$?; [ "$rc" = 0 ] || { echo "--- last output"; cat "$T/out" 2>/dev/null | tail -20; }; chmod -R u+rwx "$T" 2>/dev/null; sleep 1; rm -rf "$T" 2>/dev/null || rm -rf "$T" 2>/dev/null || true; exit "$rc"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" TMPDIR="$T/tmp"
export MEGAVIBE_TRASH_MODEL=0 MEGAVIBE_TRASH_WORKER=0 MEGAVIBE_DISK_CRIT_GB=8 MEGAVIBE_TRASH_CAP_GB=20
unset MEGAVIBE_ALLOW_CRITICAL_DISK MEGAVIBE_ALLOW_UNMEASURED_TRASH MEGAVIBE_PROJECT_VOLUME CLAUDE_CODE_SESSION_ATTENDED MEGAVIBE_TRASH_DIR MEGAVIBE_TRASH_LEDGER_DIR
mkdir -p "$HOME/.Trash" "$TMPDIR" "$T/bin" "$MEGAVIBE_HOME/scripts"
cp "$REPO"/scripts/*.py "$REPO"/scripts/*.sh "$MEGAVIBE_HOME/scripts/"
DW="$MEGAVIBE_HOME/scripts/disk-watch.sh"
REAL_DU=$(command -v du); export REAL_DU
cat > "$T/bin/df" <<'EOF'
#!/bin/bash
free=100000000
if [ "${FAKE_CRITICAL:-0}" = 1 ] && [ "${*: -1}" = / ]; then free=1000; fi
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 200000000 100000000 %s 50%% /\n' "$free"
EOF
cat > "$T/bin/du" <<'EOF'
#!/bin/bash
if [[ "${*: -1}" = */.Trash ]]; then
  [ -z "${FAKE_DU_LOG:-}" ] || echo call >> "$FAKE_DU_LOG"
  [ -z "${FAKE_DU_SLEEP:-}" ] || sleep "$FAKE_DU_SLEEP"
  if [ -n "${FAKE_DU_KB:-}" ]; then printf '%s\t%s\n' "$FAKE_DU_KB" "${*: -1}"; [ -z "${FAKE_DU_PARTIAL:-}" ] || exit 1; exit 0; fi
fi
exec "$REAL_DU" "$@"
EOF
chmod +x "$T/bin/df" "$T/bin/du"
export PATH="$T/bin:$PATH"
pass=0; ok() { pass=$((pass + 1)); printf 'ok: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; exit 1; }
cache_file() { ls "$HOME/.megavibe/trash"/size-* 2>/dev/null | grep -v '\.lock$\|\.flock$\|\.tmp\.' | head -1 || true; }
# Waits for a running background measurement, then removes cached sizes and cutoffs (files only).
clear_cache() {
  local f
  for _ in $(seq 1 240); do ls "$HOME/.megavibe/trash"/*.lock >/dev/null 2>&1 || break; sleep 0.5; done
  for f in "$HOME/.megavibe/trash"/size-*; do [ ! -f "$f" ] || rm -f "$f"; done
}

# --- A: Trash sizing --------------------------------------------------------
bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a small, fast Trash must admit"
[ ! -s "$T/out" ] || fail "a fast, measured Trash must admit silently"
ok "fast Trash admits silently (unchanged path)"

FAKE_DU_KB=22000000 bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "a measured Trash over the cap must refuse"
grep -q 'Trash exceeds 20 GiB' "$T/out" || fail "over-cap refusal names the cap"
ok "measured over-cap Trash refuses"

clear_cache
start=$SECONDS
FAKE_DU_SLEEP=45 FAKE_DU_KB=1000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a slow Trash must admit (no timeout refusal)"
[ $((SECONDS - start)) -le 30 ] || fail "admission waited for the slow du ($((SECONDS - start)) s)"
grep -q 'not fully measured (measuring did not finish in 3 seconds)' "$T/out" || fail "slow Trash warns once"
[ "$(wc -l < "$T/out")" -eq 1 ] || fail "exactly one warning line"
ok "slow Trash admits with one warning line, without waiting"

for _ in $(seq 1 600); do [ -n "$(cache_file)" ] && break; sleep 0.5; done
c=$(cache_file); [ -n "$c" ] || fail "background measurement wrote no cache"
read -r kb ts secs path < "$c"
[ "$kb" = 1000 ] && [ "$secs" -ge 3 ] && [ "$path" = "$HOME/.Trash" ] || fail "cache content: $(cat "$c")"
ok "background measurement refreshes the cache (kb=$kb, took ${secs}s)"

: > "$T/du.log"
start=$SECONDS
FAKE_DU_LOG="$T/du.log" FAKE_DU_SLEEP=45 FAKE_DU_KB=1000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "fresh slow cache must admit"
[ ! -s "$T/du.log" ] || fail "a Trash known to be slow is timed again while its cache is fresh"
[ $((SECONDS - start)) -le 30 ] || fail "fresh-cache admission waited for du"
grep -q 'known to take longer than 3 seconds' "$T/out" || fail "fresh-cache warning"
ok "fresh cache of a slow Trash: no du, immediate admission, one warning"

printf '%s %s 9 %s\n' 22000000 "$(date +%s)" "$HOME/.Trash" > "$c"
FAKE_DU_KB=1000 bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "a cached size over the cap must refuse"
grep -q 'Trash exceeds 20 GiB (at least .* by the last measurement, measured 0 min ago; a new measurement has been started' "$T/out" || fail "cache-basis refusal names its age and the new measurement"
for _ in $(seq 1 300); do read -r kb _ < "$c"; [ "$kb" = 1000 ] && break; sleep 0.5; done
[ "$kb" = 1000 ] || fail "the refusal did not start a re-measurement"
FAKE_DU_KB=1000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "after the re-measurement (Trash emptied) work proceeds"
ok "a cached over-cap size refuses, says how old it is, and re-measures; an emptied Trash is then admitted"

# A cache dated in the future (the clock went back) is stale: not known, re-measured.
printf '%s %s 9 %s\n' 22000000 "$(( $(date +%s) + 7200 ))" "$HOME/.Trash" > "$c"
FAKE_DU_SLEEP=45 FAKE_DU_KB=1000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a future-dated cache is not a known size"
grep -q 'dated in the future' "$T/out" || fail "a future-dated cache is reported as ignored"
for _ in $(seq 1 300); do read -r kb _ < "$c"; [ "$kb" = 1000 ] && break; sleep 0.5; done
[ "$kb" = 1000 ] || fail "a future-dated cache was not re-measured"
ok "a cache dated in the future is ignored and re-measured"
clear_cache
c="$HOME/.megavibe/trash/size-$(printf '%s' "$HOME/.Trash" | cksum | awk '{ print $1 }')"

printf '%s %s 9 %s\n' 1000 "$(( $(date +%s) - 3600 ))" "$HOME/.Trash" > "$c"
FAKE_DU_SLEEP=45 FAKE_DU_KB=2000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "stale cache must admit"
grep -q 'last measurement .* 60 min ago' "$T/out" || fail "stale cache is reported with its age"
for _ in $(seq 1 300); do read -r kb _ < "$c"; [ "$kb" = 2000 ] && break; sleep 0.5; done
[ "$kb" = 2000 ] || fail "stale cache was not refreshed in the background"
ok "stale cache admits with a warning and is refreshed in the background"

# Single writer: only the background worker writes the cache; a fast measurement decides
# its own admission and is never cached, so no two measurements race for the cache.
clear_cache
c="$HOME/.megavibe/trash/size-$(printf '%s' "$HOME/.Trash" | cksum | awk '{ print $1 }')"
FAKE_DU_KB=22000000 bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "a fast over-cap measurement refuses"
[ ! -e "$c" ] || fail "a fast measurement in an admission is never cached"
mkdir -p "$HOME/.megavibe/trash"; printf '%s %s 9 %s\n' 1000 "$(date +%s)" "$HOME/.Trash" > "$c"
FAKE_DU_KB=22000000 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a fresh slow cache decides without timing du again"
read -r kb _ < "$c"
[ "$kb" = 1000 ] || fail "an admission changed the cache (now $kb)"
ok "only the background worker writes the cache; admissions never do"
clear_cache

# The Trash ledger is not admission evidence: only measurements are.
clear_cache
mkdir -p "$HOME/.Trash/big mv-aaaaaaaaaaaa"
python3 - "$HOME" <<'PY'
import json, os, sys
home = sys.argv[1]; tp = os.path.join(home, ".Trash", "big mv-aaaaaaaaaaaa"); st = os.lstat(tp)
os.makedirs(os.path.join(home, ".megavibe", "trash"), exist_ok=True)
with open(os.path.join(home, ".megavibe", "trash", "ledger.jsonl"), "w") as f:
    f.write(json.dumps({"id": "aaaaaaaaaaaa", "ts": "2026-01-01T00:00:00+0000", "path": "/fixture/big", "kind": "dir",
                        "trash_path": tp, "dev": st.st_dev, "ino": st.st_ino, "kb": 2 * 1048576}) + "\n")
PY
MEGAVIBE_TRASH_CAP_GB=1 FAKE_DU_SLEEP=45 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a ledger size alone never refuses (it is not a measurement)"
ok "ledger sizes are not admission evidence: a slow Trash with a big ledger item admits"
rm -rf "$HOME/.Trash/big mv-aaaaaaaaaaaa"; : > "$HOME/.megavibe/trash/ledger.jsonl"
clear_cache

FAKE_CRITICAL=1 bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "critical disk must refuse"
grep -q 'refused: CRITICAL' "$T/out" || fail "critical refusal text"
ok "critical disk refuses"

if [ "$(id -u)" != 0 ]; then
  chmod 000 "$HOME/.Trash"
  bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "an unreadable Trash must refuse"
  grep -q 'cannot be read (Trash size incomplete)' "$T/out" || fail "unreadable refusal text"
  grep -q MEGAVIBE_ALLOW_UNMEASURED_TRASH "$T/out" || fail "unreadable refusal names the user override"
  MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "the user override admits an unreadable Trash"
  FAKE_CRITICAL=1 MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "override never lifts critical"
  chmod 755 "$HOME/.Trash"
  ok "unreadable Trash refuses (deliberate), user override admits, critical still refuses"
fi

# --- C: approval prompts need someone attending -----------------------------
ATT="$MEGAVIBE_HOME/scripts/attendance.py"
HOOK="$REPO/template/.claude/hooks/block-dangerous-bash.sh"
now() { python3 -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"; }
human() { printf '{"type":"user","origin":{"kind":"human"},"timestamp":"%s","message":{"role":"user","content":"hello"}}\n' "$(now "$1")"; }
other() { printf '{"type":"user","origin":{"kind":"%s"},"isMeta":true,"timestamp":"%s","message":{"role":"user","content":"tick"}}\n' "$1" "$(now 0)"; }
tick() { printf '{"type":"user","isMeta":true,"promptSource":"system","timestamp":"%s","message":{"role":"user","content":"Run tick"}}\n' "$(now 0)"; }
input() { printf '{"session_id":"s","transcript_path":"%s","tool_name":"Bash","tool_input":{"command":"%s"}%s}' "$1" "${2:-x}" "${3:-}"; }
human 2 > "$T/fresh.jsonl"
{ human 90; } > "$T/old.jsonl"
{ human 90; tick; other peer; other task-notification; } > "$T/away.jsonl"
{ human 2; tick; } > "$T/tick-after.jsonl"
{ human 30; printf '{"type":"user","message":{"role":"user","content":"Stop hook feedback: x"},"isMeta":true,"timestamp":"%s"}\n' "$(now 0)"; human 1; } > "$T/hookfb.jsonl"
{ tick; other peer; } > "$T/never.jsonl"
input "$T/fresh.jsonl" | python3 "$ATT" || fail "recent typed message is attended"
input "$T/old.jsonl" | python3 "$ATT" >"$T/out" && fail "a typed message 90 min old is unattended"
grep -q '90 minutes ago' "$T/out" || fail "reason names the age"
input "$T/away.jsonl" | python3 "$ATT" >/dev/null && fail "a turn started by a tick or peer is unattended"
input "$T/tick-after.jsonl" | python3 "$ATT" >/dev/null && fail "a tick 2 minutes after the user wrote is still not attended"
input "$T/hookfb.jsonl" | python3 "$ATT" || fail "hook feedback does not start a turn"
input "$T/fresh.jsonl" x ',"scheduled":true' | python3 "$ATT" >/dev/null && fail "an explicit scheduled turn is unattended"
input "$T/never.jsonl" | python3 "$ATT" >/dev/null && fail "no typed message is unattended"
MEGAVIBE_ATTENDED_MINUTES=120 bash -c "$(declare -f input); input '$T/old.jsonl' | python3 '$ATT'" || fail "window is configurable"
input "$T/fresh.jsonl" x ',"agent_id":"a1"' | python3 "$ATT" >/dev/null && fail "a subagent is never attended"
CLAUDE_CODE_SESSION_ATTENDED=1 bash -c "$(declare -f input); input '$T/never.jsonl' | python3 '$ATT'" >/dev/null && fail "the session-wide ATTENDED=1 Claude Code sets is not attendance"
CLAUDE_CODE_SESSION_ATTENDED=1 bash -c "$(declare -f input); input '$T/tick-after.jsonl' | python3 '$ATT'" >/dev/null && fail "ATTENDED=1 with a tick-started turn is still unattended"
input "$T/fresh.jsonl" | CLAUDE_CODE_SESSION_ATTENDED=0 python3 "$ATT" >/dev/null && fail "explicit unattended override"
printf '{"type":"user","origin":{"kind":"human"},"timestamp":"2099-01-01T00:00:00.000Z","message":{"role":"user","content":"x"}}\n' > "$T/future.jsonl"
input "$T/future.jsonl" | python3 "$ATT" >/dev/null && fail "a future-dated message is not attendance"
mkdir -p "$T/subagents/proj"; cp "$T/fresh.jsonl" "$T/subagents/proj/session.jsonl"
input "$T/subagents/proj/session.jsonl" | python3 "$ATT" || fail "a /subagents/ directory name alone is not a subagent"
mkdir -p "$T/s/subagents"; cp "$T/fresh.jsonl" "$T/s/subagents/agent-a1b2.jsonl"
input "$T/s/subagents/agent-a1b2.jsonl" | python3 "$ATT" >/dev/null && fail "a subagent transcript is never attended"
{ human 40; printf '{"type":"user","origin":{"kind":"human"},"promptSource":"typed","timestamp":"%s","message":{"role":"user","content":[{"type":"text","text":"see screenshot"},{"type":"image","source":{}}]}}\n' "$(now 1)"; } > "$T/image.jsonl"
input "$T/image.jsonl" | python3 "$ATT" || fail "a typed message with an image starts an attended turn"
{ printf '["human"]\n"human"\n'; human 2; printf '{"type":"user","origin":"human"}\n'; } > "$T/odd.jsonl"
input "$T/odd.jsonl" | python3 "$ATT" || fail "non-object and odd lines are skipped, not a crash"
# A typed prompt larger than the 8 MiB tail (pasted images): its record is cut, so the
# answer is unknown (the prompt appears as before), never "unattended".
python3 - "$T/big.jsonl" <<'PY'
import datetime, json, sys
ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
rec = {"type": "user", "origin": {"kind": "human"}, "promptSource": "typed", "timestamp": ts,
       "message": {"role": "user", "content": [{"type": "text", "text": "see"},
                   {"type": "image", "source": {"data": "A" * (9 * 1024 * 1024)}}]}}
open(sys.argv[1], "w").write(json.dumps(rec) + "\n")
PY
set +e; input "$T/big.jsonl" | python3 "$ATT" >/dev/null; rc=$?; set -e
[ "$rc" = 2 ] || fail "a typed prompt larger than the transcript tail must give unknown, not unattended (rc $rc)"
set +e; input "$T/missing.jsonl" | python3 "$ATT"; rc=$?; set -e
[ "$rc" = 2 ] || fail "unreadable transcript is unknown (rc $rc)"
ok "attendance: typed messages count; ticks, peers, notifications and subagents do not; overrides; unknown"

CMD='~/.megavibe/scripts/trash-empty.sh'
set +e
input "$T/away.jsonl" "$CMD" | CLAUDE_CODE_SESSION_ATTENDED=1 bash "$HOOK" 2>"$T/out"; rc=$?
set -e
[ "$rc" = 2 ] || fail "unattended empty command must be blocked before the prompt (rc $rc)"
grep -q 'nobody is attending' "$T/out" && grep -q 'Do not retry' "$T/out" || fail "refusal says what to do"
input "$T/fresh.jsonl" "$CMD" | bash "$HOOK" 2>"$T/out" || fail "attended empty command reaches the prompt"
input "$T/missing.jsonl" "$CMD" | bash "$HOOK" 2>"$T/out" || fail "unknown attendance keeps today's prompt"
input "$T/away.jsonl" "ls -la" | bash "$HOOK" 2>"$T/out" || fail "other commands are unaffected"
ok "guard refuses the empty script before the prompt when unattended; attended and unknown reach the prompt"

MON='{"tool_name":"Monitor","tool_input":{"command":"~/.megavibe/scripts/trash-empty.sh","description":"x"},"transcript_path":"'"$T/fresh.jsonl"'"}'
set +e; printf '%s' "$MON" | bash "$HOOK" 2>"$T/out"; rc=$?; set -e
[ "$rc" = 2 ] && grep -q 'Monitor tool never runs' "$T/out" || fail "the emptier through Monitor is refused (rc $rc)"
printf '{"tool_name":"Monitor","tool_input":{"command":"tail -f log | grep --line-buffered ERROR"}}' | bash "$HOOK" || fail "ordinary Monitor commands pass"
printf '{"tool_name":"Monitor","tool_input":{"command":"grep trash-empty.log build.log"}}' | bash "$HOOK" || fail "a Monitor command that only mentions a similar file name passes"
for m in 'bash ~/.megavibe/scripts/trash-empty.sh' '~/.megavibe/scripts/trash-empty.sh --all' '~/.megavibe/scripts/trash-e*'; do
  set +e; jq -n --arg c "$m" '{tool_name:"Monitor",tool_input:{command:$c}}' | bash "$HOOK" 2>/dev/null; rc=$?; set -e
  [ "$rc" = 2 ] || fail "Monitor must refuse: $m (rc $rc)"
done
ok "the emptier is refused through the Monitor tool; other Monitor commands pass"

# --- review findings: admission edge cases ----------------------------------
clear_cache
c="$HOME/.megavibe/trash/size-$(printf '%s' "$HOME/.Trash" | cksum | awk '{ print $1 }')"
printf '%s %s 9 %s\n' 22000000 "$(( $(date +%s) - 2 * 86400 ))" "$HOME/.Trash" > "$c"
FAKE_DU_SLEEP=45 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a two-day-old over-cap measurement alone must not refuse"
for _ in $(seq 1 300); do read -r kb _ < "$c"; [ "$kb" != 22000000 ] && break; sleep 0.5; done
[ "$kb" != 22000000 ] || fail "the old measurement was not replaced"
ok "history older than a day never refuses on its own and is re-measured"
if [ "$(id -u)" != 0 ]; then
  printf '%s %s 9 %s\n' 22000000 "$(date +%s)" "$HOME/.Trash" > "$c"
  chmod 000 "$HOME/.Trash"
  MEGAVIBE_ALLOW_UNMEASURED_TRASH=1 bash "$DW" admit "$T" >"$T/out" 2>&1 && { chmod 755 "$HOME/.Trash"; fail "the unreadable override must not admit a known over-cap size"; }
  chmod 755 "$HOME/.Trash"
  grep -q 'cannot be read now, so it is not measured again' "$T/out" || fail "override + known over-cap refusal text"
  ok "the unreadable-Trash override never lifts a known over-cap size"
fi
clear_cache
MEGAVIBE_TRASH_CAP_GB=1 FAKE_DU_PARTIAL=1 FAKE_DU_KB=$((2 * 1048576)) bash "$DW" admit "$T" >"$T/out" 2>&1 && fail "a partial measurement already over the cap refuses"
grep -q 'by the partial measurement' "$T/out" || fail "partial-basis refusal text"
FAKE_DU_PARTIAL=1 FAKE_DU_KB=4 bash "$DW" admit "$T" >"$T/out" 2>&1 || fail "a partial measurement under the cap admits"
grep -q 'measuring was incomplete' "$T/out" || fail "partial warning text"
for _ in $(seq 1 300); do [ -z "$(ls "$HOME/.megavibe/trash"/*.lock 2>/dev/null)" ] && break; sleep 0.5; done
[ -z "$(cache_file)" ] || fail "a partial background measurement is never cached"
ok "a partial measurement is a lower bound for its own admission only and is never cached"
clear_cache


printf 'trash-gate: %d passed, 0 failed\n' "$pass"
