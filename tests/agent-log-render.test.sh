#!/bin/bash
# /bin/bash tests/agent-log-render.test.sh
# agent-log.sh render: the view is the snapshot plus every event in name order, byte for byte;
# it does not start a process per event; an event that is gone meanwhile is skipped, an unreadable
# one leaves the old view in place; without perl the view is the same.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/agent-log-render.XXXXXX") || exit 2
trap 'chmod -R u+rwX "${T:?}"; rm -r "${T:?}"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
E="$T/a project/.agent/events"; V="$T/a project/.agent/FULL_CONTEXT.md"
mkdir -p "$E" "$T/bin"
render() { (cd "$T/a project" && PATH="$T/bin:$PATH" bash "$REPO/template/.claude/hooks/agent-log.sh" render >/dev/null 2>&1); }

printf 'snapshot, no newline at its end' > "$T/a project/.agent/snapshot.md"
render
check 'no event: the view is the snapshot' 'cmp -s "$V" "$T/a project/.agent/snapshot.md"'

# 1500 events, written in reverse, one with a space and one with a leading dash in its text
python3 - "$E" "$T/want" "$T/a project/.agent/snapshot.md" <<'PY'
import sys
folder, want, snapshot = sys.argv[1:]
events = {"20260101T%06dZ-h-%04d.md" % (n, n): "event %d \u00e4\n%s" % (n, "- line\n" * (n % 3)) for n in range(1500)}
events["20260102T000000Z-h a.md"] = "-n leading dash, no newline"
for name in sorted(events, reverse=True):
    open(folder + "/" + name, "w", encoding="utf-8").write(events[name])
with open(want, "wb") as out:
    out.write(open(snapshot, "rb").read())
    for name in sorted(events):
        out.write(events[name].encode())
PY
# Listed but gone when it is read, as when a parallel fold moved the first and a later event away.
ln -s gone "$E/20260101T000000Z-h-0.md"; ln -s gone "$E/20260101T000700Z-h-0.md"
# counts how often cat is started
printf '#!/bin/bash\necho x >> "%s"\nexec /bin/cat "$@"\n' "$T/cats" > "$T/bin/cat"; chmod +x "$T/bin/cat"
render; rc=$?
check 'every event, in name order, byte for byte' '[ "$rc" = 0 ] && cmp -s "$V" "$T/want"'
check "few processes for 1500 events ($(wc -l < "$T/cats" | tr -d ' ') cat)" '[ "$(wc -l < "$T/cats")" -le 20 ]'

# Without perl the slow loop builds the same view (30 events).
S="$T/small/.agent"; mkdir -p "$S/events" "$T/noperl"
printf 'snapshot\n' > "$S/snapshot.md"; ln -s gone "$S/events/20260101T000000Z-h-0.md"
for n in $(seq 10 39); do printf 'event %s\n' "$n" > "$S/events/20260101T0000${n}Z-h.md"; done
IFS=:; for d in $PATH; do for f in "$d"/*; do
  [ "${f##*/}" = perl ] || [ -e "$T/noperl/${f##*/}" ] || ln -s "$f" "$T/noperl/${f##*/}" 2>/dev/null; done; done; unset IFS
for p in "$PATH" "$T/noperl"; do
  (cd "$T/small" && PATH="$p" "$BASH" "$REPO/template/.claude/hooks/agent-log.sh" render >/dev/null 2>&1); mv "$S/FULL_CONTEXT.md" "$T/view$([ "$p" = "$PATH" ] && echo A || echo B)"
done
check 'without perl: the same view' '[ "$(grep -c "^event " "$T/viewA")" = 30 ] && cmp -s "$T/viewA" "$T/viewB"'

if [ "$(id -u)" != 0 ]; then
  printf 'late\n' > "$E/20260103T000000Z-h.md"; chmod 000 "$E/20260102T000000Z-h a.md"
  render; rc=$?
  check 'an unreadable event: failure, the old view stays' '[ "$rc" != 0 ] && cmp -s "$V" "$T/want"'
  check 'and no temporary file is left' '[ -z "$(find "$T/a project/.agent" -name ".FULL_CONTEXT.*")" ]'
fi
printf 'agent-log-render: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
