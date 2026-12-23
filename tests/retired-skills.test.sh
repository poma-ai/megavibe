#!/bin/bash
# init.sh points out a retired skill folder whose SKILL.md is byte-identical to
# a version megavibe shipped, and never touches it. Runs init.sh with a scratch
# HOME. Bash 3.2 compatible.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/retired-skills.XXXXXX")
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2" >/dev/null 2>&1; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf 'FAIL: %s\n' "$1" >&2; fi; }
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude"
mkdir -p "$HOME"
OLD="$T/old.md"
# The skill megavibe once shipped as `copy`, embedded so the test needs no git history.
OLD_B64='LS0tCm5hbWU6IGNvcHkKZGVzY3JpcHRpb246IENvcHkgY29udGVudCB0byBjbGlwYm9hcmQgaW4gYSBmb3JtYXQgc3VpdGVkIHRvIHRoZSB0YXJnZXQgKFNsYWNrLCBNYXJrZG93biwgcGxhaW4gdGV4dCkuIFVzZSB3aGVuIHRoZSB1c2VyIHNheXMgImNsaXAiLCAiY29weSB0aGF0IiwgImNsaXBib2FyZCIsIG9yICIvY29weSIuCmFsbG93ZWQtdG9vbHM6IEJhc2gsIEFza1VzZXJRdWVzdGlvbgp1c2VyLWludm9jYWJsZTogdHJ1ZQotLS0KCiMgQ29weSB0byBDbGlwYm9hcmQKCkNvcGllcyB0aGUgbW9zdCByZWNlbnQgb3V0cHV0IChvciBzcGVjaWZpZWQgY29udGVudCkgdG8gdGhlIGNsaXBib2FyZCBpbiB0aGUgcmlnaHQgZm9ybWF0IGZvciB0aGUgdXNlcidzIHRhcmdldC4KCiMjIFN0ZXBzCgoxLiAqKkFzayB0aGUgdXNlcioqICh1bmxlc3MgdGhleSBhbHJlYWR5IHNwZWNpZmllZCk6ICJXaGVyZSBpcyB0aGlzIGdvaW5nPyAoc2xhY2sgLyBtZCAvIHBsYWluKSIKCjIuICoqRm9ybWF0IGJhc2VkIG9uIHRhcmdldDoqKgoKICAgKipgc2xhY2tgKiog4oCUIFNsYWNrIHVzZXMgYG1ya2R3bmAsIE5PVCBNYXJrZG93bi4gQ29udmVydDoKICAgLSBgKmJvbGQqYCAobm90IGAqKmJvbGQqKmApCiAgIC0gYF9pdGFsaWNfYCAobm90IGAqaXRhbGljKmApCiAgIC0gYH5zdHJpa2V0aHJvdWdofmAgKG5vdCBgfn5zdHJpa2V0aHJvdWdofn5gKQogICAtIGAqSEVBRElORypgIG9uIGl0cyBvd24gbGluZSAobm8gYCNgIGhlYWRpbmdzKQogICAtIE5vIG1hcmtkb3duIHRhYmxlcyDigJQgdXNlIGNvZGUtYmxvY2sgQVNDSUkgdGFibGVzICh0cmlwbGUgYmFja3RpY2spIG9yIGJ1bGxldCBsaXN0cwogICAtIGA8dXJsfHRleHQ+YCBsaW5rcyAobm90IGBbdGV4dF0odXJsKWApCiAgIC0gQ29kZTogc2luZ2xlIGJhY2t0aWNrIGZvciBpbmxpbmUsIHRyaXBsZSBiYWNrdGljayBmb3IgYmxvY2tzIChzYW1lIGFzIG1hcmtkb3duKQoKICAgKipgbWRgKiog4oCUIENsZWFuIEdpdEh1Yi1GbGF2b3JlZCBNYXJrZG93bjoKICAgLSBUYWJsZXMsIGhlYWRpbmdzLCBsaW5rcyBhbGwgc3RhbmRhcmQgR0ZNCiAgIC0gTm8gaGFyZCB3cmFwcywgbm8gZ3V0dGVyIGFydGlmYWN0cywgbm8gbGluZS1udW1iZXIgcHJlZml4ZXMKCiAgICoqYHBsYWluYCoqIOKAlCBObyBmb3JtYXR0aW5nIGF0IGFsbDoKICAgLSBTdHJpcCBhbGwgbWFya3VwCiAgIC0gVXNlIGluZGVudGF0aW9uIGFuZCB3aGl0ZXNwYWNlIGZvciBzdHJ1Y3R1cmUKCjMuICoqQ29weSB0byBjbGlwYm9hcmQqKiB1c2luZyB0aGUgcGxhdGZvcm0gdG9vbDoKICAgLSBtYWNPUzogYHBiY29weWAKICAgLSBMaW51eDogYHhjbGlwIC1zZWxlY3Rpb24gY2xpcGJvYXJkYCBvciBgeHNlbCAtLWNsaXBib2FyZGAKICAgLSBXaW5kb3dzL1dTTDogYGNsaXAuZXhlYAoKNC4gKipDb25maXJtKiogd2l0aCBhIG9uZS1saW5lIG1lc3NhZ2U6ICJDb3BpZWQgKHNsYWNrL21kL3BsYWluKSDigJQgTiBsaW5lcyIKCiMjIE5vdGVzCgotIElmIHRoZSB1c2VyIHNheXMganVzdCAiY29weSB0aGF0IiBvciAiY2xpcCIgd2l0aG91dCBhIHRhcmdldCwgYWx3YXlzIGFzay4KLSBJZiB0aGV5IHNheSAiY29weSBmb3Igc2xhY2siIG9yICJzbGFjayBjb3B5Iiwgc2tpcCB0aGUgcXVlc3Rpb24g4oCUIHRhcmdldCBpcyBgc2xhY2tgLgotIElmIHRoZXkgc2F5ICJjb3B5IiB3aXRoIG5vIHByaW9yIG91dHB1dCB0byBjb3B5LCBhc2sgd2hhdCB0aGV5IHdhbnQgY29waWVkLgo='
{ printf '%s' "$OLD_B64" | base64 -d || printf '%s' "$OLD_B64" | base64 -D; } > "$OLD" 2>/dev/null
check 'fixture hash matches init.sh list' 'grep -q "$(shasum -a 256 "$OLD" | cut -d" " -f1)" "$REPO/init.sh"'
TAIL=": .claude/skills/NAME/SKILL.md is megavibe's old copy; check the folder for files of your own before removing it"
LINE="megavibe retired the /copy skill (it is now /clip)${TAIL//NAME/copy}"
# Every init run records its exit status; the last check asserts that all of them were 0.
run() { local o rc; o=$(bash "$REPO/init.sh" "$1" 2>&1); rc=$?; echo "$rc" >> "$T/rcs"; printf '%s\n' "$o"; }
plant() { mkdir -p "$1/.claude/skills/copy"; cp "${2:-$OLD}" "$1/.claude/skills/copy/SKILL.md"; }
count_line() { printf '%s\n' "$1" | grep -cF "$LINE"; }

# 1. A matching copy: one line per run, folder untouched, even when git tracks it.
P="$T/p1"; mkdir -p "$P"; plant "$P"
out=$(run "$P")
check 'matching copy produces the line once' '[ "$(count_line "$out")" = 1 ]'
check 'matching copy is byte-identical' 'cmp -s "$OLD" "$P/.claude/skills/copy/SKILL.md"'
check 'clip still installed' '[ -f "$P/.claude/skills/clip/SKILL.md" ]'
out2=$(run "$P")
check 'second run says the same, folder still there' '[ "$(count_line "$out2")" = 1 ] && cmp -s "$OLD" "$P/.claude/skills/copy/SKILL.md"'
P="$T/p2"; mkdir -p "$P"; git -C "$P" init -q; plant "$P"; git -C "$P" add .claude/skills/copy/SKILL.md
out=$(run "$P")
check 'tracked copy: line, untouched' '[ "$(count_line "$out")" = 1 ] && cmp -s "$OLD" "$P/.claude/skills/copy/SKILL.md"'

# 2. A modified copy: no line, untouched.
P="$T/p3"; mkdir -p "$P"; plant "$P"; echo "local edit" >> "$P/.claude/skills/copy/SKILL.md"
cp "$P/.claude/skills/copy/SKILL.md" "$T/edited.md"
out=$(run "$P")
check 'modified copy is silent' '[ "$(count_line "$out")" = 0 ] && ! printf "%s" "$out" | grep -q "retired the /copy"'
check 'modified copy is untouched' 'cmp -s "$T/edited.md" "$P/.claude/skills/copy/SKILL.md"'

# 3. No folder: silent.
P="$T/p4"; mkdir -p "$P"
out=$(run "$P")
check 'missing folder is silent' '! printf "%s" "$out" | grep -q "retired the"'
P="$T/p5"; mkdir -p "$P/.claude/skills/copy"
out=$(run "$P")
check 'empty folder is silent and kept' '! printf "%s" "$out" | grep -q "retired the" && [ -d "$P/.claude/skills/copy" ]'

# 4. Odd layouts: no crash, nothing touched.
P="$T/p6"; mkdir -p "$P/.claude/skills" "$T/elsewhere"; cp "$OLD" "$T/elsewhere/SKILL.md"
ln -s "$T/elsewhere" "$P/.claude/skills/copy"
run "$P" >/dev/null; rc=$?
check 'symlinked folder: init completes, target untouched' '[ -f "$P/.claude/skills/clip/SKILL.md" ] && cmp -s "$OLD" "$T/elsewhere/SKILL.md" && [ -L "$P/.claude/skills/copy" ]'
P="$T/p7"; mkdir -p "$P"; plant "$P"; chmod 000 "$P/.claude/skills/copy/SKILL.md"
out=$(run "$P")
check 'unreadable SKILL.md: init completes, silent' '[ -f "$P/.claude/skills/clip/SKILL.md" ] && ! printf "%s" "$out" | grep -q "retired the"'
chmod 644 "$P/.claude/skills/copy/SKILL.md"
P="$T/p8"; mkdir -p "$P"; plant "$P"; : > "$P/.claude/skills/copy/$(printf 'a\nb')"
out=$(run "$P")
check 'newline-named extra file: init completes, files untouched' '[ -f "$P/.claude/skills/clip/SKILL.md" ] && cmp -s "$OLD" "$P/.claude/skills/copy/SKILL.md"'
M="$T/main"; mkdir -p "$M"; git -C "$M" init -q; plant "$M"; git -C "$M" add .claude/skills/copy/SKILL.md
W="$T/wt"; mkdir -p "$W"; ln -s "$M/.claude" "$W/.claude"
run "$W" >/dev/null
check 'linked .claude: the other copy is untouched' 'cmp -s "$OLD" "$M/.claude/skills/copy/SKILL.md"'
P="$T/p9"; mkdir -p "$P/.git" "$P/sub"; : > "$P/.git/HEAD"; plant "$P/sub"
( cd "$P/sub" && bash "$REPO/init.sh" . >/dev/null 2>&1 )
check 'corrupt ancestor repo: copy untouched' 'cmp -s "$OLD" "$P/sub/.claude/skills/copy/SKILL.md"'

# 5. compact-context (older shipped version) is noted; prune-context is silent while shipped.
CC="$T/cc.md"
CC_B64='LS0tCm5hbWU6IGNvbXBhY3QtY29udGV4dApkZXNjcmlwdGlvbjogU2VsZWN0aXZlbHkgY29tcGFjdCBGVUxMX0NPTlRFWFQubWQgdXNpbmcgR2VtaW5pIHRvIGlkZW50aWZ5IHJlZHVuZGFudCBsaW5lcy4gVXNlIG9ubHkgd2hlbiBGVUxMX0NPTlRFWFQubWQgaXMgdmVyeSBsYXJnZSAoNTAwKyBsaW5lcykuCmRpc2FibGUtbW9kZWwtaW52b2NhdGlvbjogdHJ1ZQphbGxvd2VkLXRvb2xzOiBSZWFkLCBXcml0ZSwgRWRpdCwgR2xvYgotLS0KCiMgU2VsZWN0aXZlIENvbnRleHQgQ29tcGFjdGlvbgoKVXNlIEdlbWluaSB0byBzdXJnaWNhbGx5IHJlbW92ZSByZWR1bmRhbnQgbGluZXMgZnJvbSBGVUxMX0NPTlRFWFQubWQgd2hpbGUgcHJlc2VydmluZyBhbGwgaW1wb3J0YW50IGNvbnRleHQuCgojIyBQcmVyZXF1aXNpdGVzCgotIEdlbWluaSBNQ1AgbXVzdCBiZSBhdmFpbGFibGUgKGNhbGwgYG1jcF9fZ2VtaW5pLWNsaV9fcGluZ2AgZmlyc3QpCi0gRlVMTF9DT05URVhULm1kIHNob3VsZCBiZSBsYXJnZSBlbm91Z2ggdG8gd2FycmFudCBjb21wYWN0aW9uICg1MDArIGxpbmVzKQotIElmIEdlbWluaSBpcyB1bmF2YWlsYWJsZSwgaW5mb3JtIHRoZSB1c2VyIGFuZCBzdG9wIOKAlCBkbyBOT1QgY29tcGFjdCBtYW51YWxseQoKIyMgU3RlcHMKCjEuICoqQ2hlY2sgc2l6ZS4qKiBSZWFkIGAuYWdlbnQvRlVMTF9DT05URVhULm1kYCBhbmQgY291bnQgbGluZXMuIElmIHVuZGVyIDUwMCBsaW5lcywgdGVsbCB0aGUgdXNlciBpdCdzIG5vdCB3b3J0aCBjb21wYWN0aW5nIHlldCBhbmQgc3RvcC4KCjIuICoqQXJjaGl2ZSB0aGUgb3JpZ2luYWwuKiogQ29weSB0aGUgY3VycmVudCBmaWxlOgogICBgYGAKICAgY3AgLmFnZW50L0ZVTExfQ09OVEVYVC5tZCAuYWdlbnQvTE9HUy9GVUxMX0NPTlRFWFQucHJlLWNvbXBhY3QubWQKICAgYGBgCgozLiAqKlNlbmQgdG8gR2VtaW5pKiogd2l0aCB0aGlzIHByb21wdDoKCiAgID4gUmVhZCB0aGlzIGVudGlyZSBjb250ZXh0IGxvZy4gSWRlbnRpZnkgbGluZXMgdGhhdCBhcmUgcmVkdW5kYW50LCBzdXBlcnNlZGVkIGJ5IGxhdGVyIGVudHJpZXMsIG9yIG5vIGxvbmdlciByZWxldmFudC4KICAgPgogICA+IE91dHB1dCBPTkxZIHRoZSBsaW5lIG51bWJlcnMgdG8gcmVtb3ZlLCBncm91cGVkIGJ5IHJlYXNvbi4KICAgPgogICA+ICoqUHJlc2VydmU6KiogYWxsIGRlY2lzaW9ucywgYWxsIG9wZW4gdGFzayByZWZlcmVuY2VzLCBhbGwgbGVzc29ucyBsZWFybmVkLCBhbGwgYXJjaGl0ZWN0dXJhbCBjb250ZXh0LgogICA+ICoqUmVtb3ZlOioqIGR1cGxpY2F0ZSBzdGF0dXMgdXBkYXRlcywgcmVzb2x2ZWQgaXNzdWUgZGVzY3JpcHRpb25zLCBzdGFsZSBwcm9ncmVzcyBub3Rlcy4KCjQuICoqUmVtb3ZlIG9ubHkgdGhlIGlkZW50aWZpZWQgbGluZXMuKiogVXNlIHRoZSBFZGl0IHRvb2wgdG8gcmVtb3ZlIGVhY2ggZ3JvdXAgb2YgbGluZXMgR2VtaW5pIGlkZW50aWZpZWQuIFdvcmsgaW4gcmV2ZXJzZSBvcmRlciAoaGlnaGVzdCBsaW5lIG51bWJlcnMgZmlyc3QpIHRvIGF2b2lkIG9mZnNldCBkcmlmdC4KCjUuICoqQXBwZW5kIGEgY29tcGFjdGlvbiBub3RlKiogYXQgdGhlIGVuZCBvZiBGVUxMX0NPTlRFWFQubWQ6CiAgIGBgYAogICAtLS0gQ29tcGFjdGVkIG9uIFlZWVktTU0tREQ6IHJlbW92ZWQgTiBsaW5lcyAoR2VtaW5pLXNlbGVjdGVkKSAtLS0KICAgYGBgCgo2LiAqKlJlcG9ydCByZXN1bHRzKiogdG8gdGhlIHVzZXI6IGhvdyBtYW55IGxpbmVzIGJlZm9yZSwgaG93IG1hbnkgcmVtb3ZlZCwgaG93IG1hbnkgcmVtYWluLgoKIyMgUnVsZXMKCi0gVGhpcyBpcyBhICoqcmFyZSBvcGVyYXRpb24qKi4gTW9zdCBwcm9qZWN0cyB3aWxsIG5ldmVyIG5lZWQgaXQuCi0gTkVWRVIgY29tcGFjdCB3aXRob3V0IEdlbWluaSDigJQgaHVtYW4gb3IgQ2xhdWRlIGp1ZGdtZW50IGlzIHRvbyBsb3NzeS4KLSBORVZFUiBkZWxldGUgdGhlIGFyY2hpdmUgdW50aWwgdGhlIHVzZXIgY29uZmlybXMgdGhlIGNvbXBhY3Rpb24gbG9va3MgZ29vZC4KLSBJZiBpbiBkb3VidCBhYm91dCB3aGV0aGVyIHRvIHJlbW92ZSBhIGxpbmUsIGtlZXAgaXQuCg=='
{ printf '%s' "$CC_B64" | base64 -d || printf '%s' "$CC_B64" | base64 -D; } > "$CC" 2>/dev/null
P="$T/p10"; mkdir -p "$P/.claude/skills/compact-context"; cp "$CC" "$P/.claude/skills/compact-context/SKILL.md"
out=$(run "$P")
check 'old compact-context copy is noted once' '[ "$(printf "%s\n" "$out" | grep -cF "megavibe retired the /compact-context skill (use .claude/hooks/agent-log.sh fold instead)")" = 1 ] && cmp -s "$CC" "$P/.claude/skills/compact-context/SKILL.md"'
check 'prune-context: no note, and installed only while shipped' '! printf "%s" "$out" | grep -q "retired the /prune-context" && { [ ! -d "$REPO/template/.claude/skills/prune-context" ] || [ -f "$P/.claude/skills/prune-context/SKILL.md" ]; }'
P="$T/p11"; mkdir -p "$P"
out=$(run "$P")
check 'a fresh project prints nothing about retired skills' '! printf "%s" "$out" | grep -q "retired the"'
out=$(run "$P")
check 'a second run on a clean project is also silent' '! printf "%s" "$out" | grep -q "retired the"'

# 6. prune-context: silent while the template ships it, noted once the template does not.
PC="$T/pc.md"
PC_B64='LS0tCm5hbWU6IHBydW5lLWNvbnRleHQKZGVzY3JpcHRpb246IFNlbGVjdGl2ZWx5IHBydW5lIHJlZHVuZGFudCBsaW5lcyBmcm9tIC5hZ2VudC9GVUxMX0NPTlRFWFQubWQgdmlhIEFJIChHZW1pbmkvQ29kZXgpLiBVc2Ugd2hlbiBGVUxMX0NPTlRFWFQubWQgaGFzIGdyb3duIGxhcmdlICg1MDArIGxpbmVzKS4gRGlzdGluY3QgZnJvbSAvY29tcGFjdCAoQ2xhdWRlIENvZGUgYnVpbHQtaW4sIHdoaWNoIHN1bW1hcml6ZXMgdGhlIGxpdmUgY29udmVyc2F0aW9uKS4KZGlzYWJsZS1tb2RlbC1pbnZvY2F0aW9uOiB0cnVlCmFsbG93ZWQtdG9vbHM6IFJlYWQsIFdyaXRlLCBFZGl0LCBHbG9iCi0tLQoKIyBQcnVuZSBGVUxMX0NPTlRFWFQubWQgKHNlbGVjdGl2ZSBsaW5lIHJlbW92YWwpCgo+ICoqTm90IHRvIGJlIGNvbmZ1c2VkIHdpdGggYC9jb21wYWN0YC4qKiBgL2NvbXBhY3RgIGlzIENsYXVkZSBDb2RlJ3MgYnVpbHQtaW4gY29udmVyc2F0aW9uIHN1bW1hcml6ZXIuIGAvcHJ1bmUtY29udGV4dGAgcmVtb3ZlcyByZWR1bmRhbnQgbGluZXMgZnJvbSB0aGUgZHVyYWJsZSBgLmFnZW50L0ZVTExfQ09OVEVYVC5tZGAgbG9nLiBTZWUgdGhlICJXaGljaCBjb21wYWN0aW9uIGRvIEkgbmVlZD8iIHRhYmxlIGluIGBDTEFVREUubWRgLgoKVXNlIEdlbWluaSAob3IgdGhlIHN0YW5kYXJkIGZhbGxiYWNrIGNoYWluKSB0byBzdXJnaWNhbGx5IHJlbW92ZSByZWR1bmRhbnQgbGluZXMgZnJvbSBgLmFnZW50L0ZVTExfQ09OVEVYVC5tZGAgd2hpbGUgcHJlc2VydmluZyBhbGwgaW1wb3J0YW50IGNvbnRleHQuCgojIyBQcmVyZXF1aXNpdGVzCgotIEF0IGxlYXN0IG9uZSBiYWNrZW5kIG11c3QgYmUgYXZhaWxhYmxlLiBUcnkgaW4gb3JkZXI6IEdlbWluaSBNQ1Ag4oaSIGAkR0VNSU5JX0FQSV9LRVlgIGN1cmwg4oaSIENvZGV4IE1DUCDihpIgQ2xhdWRlIHN1YmFnZW50IChsYXN0IHJlc29ydCkKLSBGVUxMX0NPTlRFWFQubWQgc2hvdWxkIGJlIGxhcmdlIGVub3VnaCB0byB3YXJyYW50IGNvbXBhY3Rpb24gKDUwMCsgbGluZXMpCi0gVGhlIENsYXVkZSBzdWJhZ2VudCBoYXMgYSAyMDBLIHRva2VuIHdpbmRvdyDigJQgZm9yIHZlcnkgbGFyZ2UgbG9ncywgaXQgbWF5IG5lZWQgdG8gcHJvY2VzcyBpbiBjaHVua3MKCiMjIFN0ZXBzCgoxLiAqKkNoZWNrIHNpemUuKiogUmVhZCBgLmFnZW50L0ZVTExfQ09OVEVYVC5tZGAgYW5kIGNvdW50IGxpbmVzLiBJZiB1bmRlciA1MDAgbGluZXMsIHRlbGwgdGhlIHVzZXIgaXQncyBub3Qgd29ydGggY29tcGFjdGluZyB5ZXQgYW5kIHN0b3AuCgoyLiAqKkFyY2hpdmUgdGhlIG9yaWdpbmFsLioqIENvcHkgdGhlIGN1cnJlbnQgZmlsZToKICAgYGBgCiAgIGNwIC5hZ2VudC9GVUxMX0NPTlRFWFQubWQgLmFnZW50L0xPR1MvRlVMTF9DT05URVhULnByZS1jb21wYWN0Lm1kCiAgIGBgYAoKMy4gKipTZW5kIHRvIHRoZSBiYWNrZW5kKiogKHVzaW5nIHRoZSBzdGFuZGFyZCBmYWxsYmFjayBjaGFpbikgd2l0aCB0aGlzIHByb21wdDoKCiAgID4gUmVhZCB0aGlzIGVudGlyZSBjb250ZXh0IGxvZy4gSWRlbnRpZnkgbGluZXMgdGhhdCBhcmUgcmVkdW5kYW50LCBzdXBlcnNlZGVkIGJ5IGxhdGVyIGVudHJpZXMsIG9yIG5vIGxvbmdlciByZWxldmFudC4KICAgPgogICA+IE91dHB1dCBPTkxZIHRoZSBsaW5lIG51bWJlcnMgdG8gcmVtb3ZlLCBncm91cGVkIGJ5IHJlYXNvbi4KICAgPgogICA+ICoqUHJlc2VydmU6KiogYWxsIGRlY2lzaW9ucywgYWxsIG9wZW4gdGFzayByZWZlcmVuY2VzLCBhbGwgbGVzc29ucyBsZWFybmVkLCBhbGwgYXJjaGl0ZWN0dXJhbCBjb250ZXh0LgogICA+ICoqUmVtb3ZlOioqIGR1cGxpY2F0ZSBzdGF0dXMgdXBkYXRlcywgcmVzb2x2ZWQgaXNzdWUgZGVzY3JpcHRpb25zLCBzdGFsZSBwcm9ncmVzcyBub3Rlcy4KCjQuICoqUmVtb3ZlIG9ubHkgdGhlIGlkZW50aWZpZWQgbGluZXMuKiogVXNlIHRoZSBFZGl0IHRvb2wgdG8gcmVtb3ZlIGVhY2ggZ3JvdXAgb2YgbGluZXMgdGhlIGJhY2tlbmQgaWRlbnRpZmllZC4gV29yayBpbiByZXZlcnNlIG9yZGVyIChoaWdoZXN0IGxpbmUgbnVtYmVycyBmaXJzdCkgdG8gYXZvaWQgb2Zmc2V0IGRyaWZ0LgoKNS4gKipBcHBlbmQgYSBjb21wYWN0aW9uIG5vdGUqKiBhdCB0aGUgZW5kIG9mIEZVTExfQ09OVEVYVC5tZDoKICAgYGBgCiAgIC0tLSBDb21wYWN0ZWQgb24gWVlZWS1NTS1ERDogcmVtb3ZlZCBOIGxpbmVzIChHZW1pbmktc2VsZWN0ZWQpIC0tLQogICBgYGAKCjYuICoqUmVwb3J0IHJlc3VsdHMqKiB0byB0aGUgdXNlcjogaG93IG1hbnkgbGluZXMgYmVmb3JlLCBob3cgbWFueSByZW1vdmVkLCBob3cgbWFueSByZW1haW4uCgojIyBSdWxlcwoKLSBUaGlzIGlzIGEgKipyYXJlIG9wZXJhdGlvbioqLiBNb3N0IHByb2plY3RzIHdpbGwgbmV2ZXIgbmVlZCBpdC4KLSBORVZFUiBjb21wYWN0IHdpdGhvdXQgYW4gQUkgYmFja2VuZCDigJQgaHVtYW4ganVkZ21lbnQgaXMgdG9vIGxvc3N5LiBVc2UgdGhlIHN0YW5kYXJkIGZhbGxiYWNrIGNoYWluLgotIE5FVkVSIGRlbGV0ZSB0aGUgYXJjaGl2ZSB1bnRpbCB0aGUgdXNlciBjb25maXJtcyB0aGUgY29tcGFjdGlvbiBsb29rcyBnb29kLgotIElmIGluIGRvdWJ0IGFib3V0IHdoZXRoZXIgdG8gcmVtb3ZlIGEgbGluZSwga2VlcCBpdC4K'
{ printf '%s' "$PC_B64" | base64 -d || printf '%s' "$PC_B64" | base64 -D; } > "$PC" 2>/dev/null
check 'prune-context fixture hash is listed' 'grep -q "$(shasum -a 256 "$PC" | cut -d" " -f1)" "$REPO/init.sh"'
P="$T/p12"; mkdir -p "$P/.claude/skills/prune-context"; cp "$PC" "$P/.claude/skills/prune-context/SKILL.md"
if [ -d "$REPO/template/.claude/skills/prune-context" ]; then
  out=$(run "$P")
  check 'template ships prune-context: no note' '! printf "%s" "$out" | grep -q "retired the /prune-context"'
fi
# The same project against a template that no longer ships it.
MV2="$T/mv2"; mkdir -p "$MV2"; cp -R "$REPO/init.sh" "$REPO/scripts" "$REPO/template" "$MV2/"
[ ! -d "$MV2/template/.claude/skills/prune-context" ] || mv "$MV2/template/.claude/skills/prune-context" "$T/pc.off"
P="$T/p13"; mkdir -p "$P/.claude/skills/prune-context"; cp "$PC" "$P/.claude/skills/prune-context/SKILL.md"
out=$(bash "$MV2/init.sh" "$P" 2>&1); echo "$?" >> "$T/rcs"
check 'template dropped prune-context: one note' '[ "$(printf "%s\n" "$out" | grep -cF "megavibe retired the /prune-context skill (use .claude/hooks/agent-log.sh fold instead)")" = 1 ] && cmp -s "$PC" "$P/.claude/skills/prune-context/SKILL.md"'

# 7. The note says what is megavibe's, and names the link target for a linked layout.
P="$T/p14"; mkdir -p "$P/.claude/skills"; plant "$T/elsewhere3"; ln -s "$T/elsewhere3/.claude/skills/copy" "$P/.claude/skills/copy"
out=$(run "$P")
check 'linked folder: note names the resolved path' 'printf "%s" "$out" | grep -qF "(linked: $(cd "$T/elsewhere3/.claude/skills/copy" && pwd -P))"'
check 'the note warns about files of your own' 'printf "%s" "$out" | grep -qF "check the folder for files of your own before removing it"'
# Project paths with a backslash, and with a newline, still hash and match.
P="$T/we\\ird"; mkdir -p "$P"; plant "$P"
out=$(run "$P")
check 'backslash in the project path still matches' '[ "$(count_line "$out")" = 1 ]'
P="$T/new
line"; mkdir -p "$P"; plant "$P"
out=$(run "$P")
check 'newline in the project path still matches' '[ "$(count_line "$out")" = 1 ]'
# A template directory without SKILL.md is not "still shipped".
MV3="$T/mv3"; mkdir -p "$MV3"; cp -R "$REPO/init.sh" "$REPO/scripts" "$REPO/template" "$MV3/"
mkdir -p "$MV3/template/.claude/skills/copy"
P="$T/p15"; mkdir -p "$P"; plant "$P"
out=$(bash "$MV3/init.sh" "$P" 2>&1); echo "$?" >> "$T/rcs"
check 'an empty template directory does not count as shipped' '[ "$(count_line "$out")" = 1 ]'

printf 'init exit statuses (%s runs): %s\n' "$(wc -l < "$T/rcs" | tr -d ' ')" "$(tr '\n' ' ' < "$T/rcs")" >&2
check 'every init run exited 0' '[ "$(wc -l < "$T/rcs" | tr -d " ")" -ge 15 ] && ! grep -qv "^0$" "$T/rcs"'

printf 'passed=%s failed=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
