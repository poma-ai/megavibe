#!/bin/bash
# /bin/bash tests/tick.test.sh
# One watch tick against a fake `gh` (canned JSON per endpoint): the window is exact and
# moves only when the tick marks it; your own and bot activity is left out; people from
# the config are marked; an open review request is listed every tick; auth and gh
# failures are reported, not retried.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/tick.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; fi; }
NOW=1793544000            # 2026-11-01T14:40:00Z; the default window starts 40 min earlier, 14:00:00Z
mkdir -p "$T/fix" "$T/bin" "$T/mv/personal"

# --- fixtures: times relative to the window --------------------------------
cat > "$T/fix/pulls.json" <<'EOF'
[{"number":7,"title":"fix: the frame keeps its picture","updated_at":"2026-11-01T14:30:00Z","user":{"login":"alice"},"state":"open","draft":false},
 {"number":9,"title":"my own push","updated_at":"2026-11-01T14:20:00Z","user":{"login":"me"},"state":"open","draft":false},
 {"number":10,"title":"bot bump","updated_at":"2026-11-01T14:25:00Z","user":{"login":"linkbot[bot]"},"state":"open","draft":false},
 {"number":11,"title":"touched after the cutoff","updated_at":"2026-11-01T14:40:01Z","user":{"login":"carol"},"state":"open","draft":false},
 {"number":8,"title":"old one","updated_at":"2026-11-01T13:00:00Z","user":{"login":"alice"},"state":"closed","draft":false}]
EOF
cat > "$T/fix/reviews7.json" <<'EOF'
[{"user":{"login":"alice"},"state":"APPROVED","submitted_at":"2026-11-01T14:31:00Z","body":"Looks good\nnow"},
 {"user":{"login":"me"},"state":"CHANGES_REQUESTED","submitted_at":"2026-11-01T14:32:00Z","body":"mine"},
 {"user":{"login":"carol"},"state":"COMMENTED","submitted_at":"2026-11-01T13:50:00Z","body":"before the window"}]
EOF
cat > "$T/fix/reviews11.json" <<'EOF'
[{"user":{"login":"alice"},"state":"APPROVED","submitted_at":"2026-11-01T14:30:30Z","body":null}]
EOF
cat > "$T/fix/issues.json" <<'EOF'
[{"user":null,"created_at":"2026-11-01T14:11:00Z","html_url":"https://example.test/pr/7#c9","body":"ghost account"},
{"user":{"login":"bob"},"created_at":"2026-11-01T14:10:00Z","html_url":"https://example.test/pr/7#c1","body":"Could you look at the P1?"},
 {"user":{"login":"bob"},"created_at":"2026-11-01T14:40:00Z","html_url":"https://example.test/pr/7#c4","body":"at the mark: Grüße"},
 {"user":{"login":"bob"},"created_at":"2026-11-01T14:40:01Z","html_url":"https://example.test/pr/7#c5","body":"one second after the mark"},
 {"user":{"login":"me"},"created_at":"2026-11-01T14:12:00Z","html_url":"https://example.test/pr/7#c2","body":"my own comment"},
 {"user":{"login":"linkbot[bot]"},"created_at":"2026-11-01T14:13:00Z","html_url":"https://example.test/pr/7#c3","body":"<!-- linkback -->"},
 {"user":{"login":"bob"},"created_at":"2026-11-01T13:30:00Z","html_url":"https://example.test/pr/7#c0","body":"too old"}]
EOF
cat > "$T/fix/pullcomments.json" <<'EOF'
[{"user":{"login":"alice"},"created_at":"2026-11-01T14:15:00Z","html_url":"https://example.test/pr/7#r1","body":"line 12: off by one"}]
EOF
cat > "$T/fix/search.json" <<'EOF'
[{"repository":{"nameWithOwner":"Org/A"},"number":7,"title":"fix: the frame keeps its picture","updatedAt":"2026-11-01T14:30:00Z"},
 {"repository":{"nameWithOwner":"org/other"},"number":3,"title":"not watched","updatedAt":"2026-11-01T14:30:00Z"}]
EOF
# the fake gh: serves a fixture per endpoint shape. GH_SHIM_FAIL=1 fails the identity call,
# GH_SHIM_FAIL=comments fails the issue-comments call, GH_SHIM_PAGES=1 serves 100 in-window
# PRs on page 1 and the fixture on page 2 (the paging loop must fetch both).
cat > "$T/bin/gh" <<EOF
#!/bin/bash
FIX="$T/fix"
case "\$*" in
  "api user --jq .login") [ "\${GH_SHIM_FAIL:-0}" = 1 ] && exit 1; echo me ;;
  "search prs "*) q=\$(printf '%s\\n' "\$@" | awk 'p{q=q "repo:" \$0 " "; p=0} \$0=="--repo"{p=1} END{print length(q)}'); [ "\$q" -le 256 ] || { echo "gh shim: \$q characters of repo qualifiers" >&2; exit 1; }
    case "\$*" in *"--repo org/a "*) if [ "\${GH_SHIM_RRNUM:-0}" = 1 ]; then echo '[{"repository":{"nameWithOwner":"org/a"},"number":7,"title":12345,"updatedAt":"x"}]'; else cat "\$FIX/search.json"; fi ;; *) echo '[]' ;; esac ;;
  "api repos/org/a/pulls?"*"&page=1")
    if [ "\${GH_SHIM_PAGES:-0}" = 1 ]; then jq -c '[range(100) | {number: (1000 + .), title: "bulk \\(.)", updated_at: "2026-11-01T14:35:00Z", user: {login: "carol"}, state: "open", draft: false}]' -n
    else cat "\$FIX/pulls.json"; fi ;;
  "api repos/org/a/pulls?"*"&page=2") cat "\$FIX/pulls.json" ;;
  "api repos/org/a/pulls/7/reviews?"*) cat "\$FIX/reviews7.json" ;;
  "api repos/org/a/pulls/11/reviews?"*) cat "\$FIX/reviews11.json" ;;
  "api repos/org/a/pulls/"*"/reviews?"*) echo '[]' ;;
  "api repos/org/a/issues/comments?"*"&page=1") [ "\${GH_SHIM_FAIL:-0}" = comments ] && { echo '{"message":"Bad credentials"}'; exit 1; }
    if [ "\${GH_SHIM_MANY:-0}" = 1 ]; then jq -c -n '[range(70) | {user: {login: "bob"}, created_at: "2026-11-01T14:2\\(. % 10):00Z", html_url: "https://example.test/i/\\(.)", body: "bulk comment \\(.)"}]'; else cat "\$FIX/issues.json"; fi ;;
  "api repos/org/a/pulls/comments?"*"&page=1") cat "\$FIX/pullcomments.json" ;;
  "api repos/"*"/pulls?"*|"api repos/"*"/comments?"*|"api repos/"*"/reviews?"*) echo '[]' ;;
  *) echo "gh shim: unexpected call: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"
# Linear answers: comments as before, plus issues created in the window and the viewer's
# assigned issues that changed in it (u1 is the viewer, display name "Me").
LCOMMENTS='[{"createdAt":"2026-11-01T14:20:00.123Z","url":"https://linear.test/c1","user":{"id":"u2","name":"Alice A"},"issue":{"identifier":"PRJ-1"},"body":"please check"},{"createdAt":"2026-11-01T14:21:00.000Z","url":"https://linear.test/c2","user":{"id":"u3","name":"Me"},"issue":{"identifier":"PRJ-2"},"body":"same display name, other person"},{"createdAt":"2026-11-01T14:22:00.000Z","url":"https://linear.test/c3","user":{"id":"u1","name":"Me"},"issue":{"identifier":"PRJ-3"},"body":"my own"}]'
li() {   # li ID CREATED UPDATED CREATOR_ID CREATOR_NAME ASSIGNEE_ID ASSIGNEE_NAME TITLE [HISTORY_JSON]
  jq -cn --arg id "$1" --arg c "$2" --arg u "$3" --arg ci "$4" --arg cn "$5" --arg ai "$6" --arg an "$7" --arg t "$8" --argjson h "${9:-[]}" \
    '{identifier: $id, title: $t, url: "https://linear.test/\($id)", createdAt: $c, updatedAt: $u, state: {name: "Todo"}, creator: {id: $ci, name: $cn},
      assignee: (if $ai == "" then null else {id: $ai, name: $an} end), history: {nodes: $h}}'
}
hist() { jq -cn --arg c "$1" --arg a "$2" --arg to "$3" '[{createdAt: $c, actor: (if $a == "" then null else {id: $a} end), toAssignee: {id: $to}}]'; }
linear_answer() {   # linear_answer ASSIGNED_JSON ISSUES_JSON > file
  jq -cn --argjson c "$LCOMMENTS" --argjson a "$1" --argjson i "$2" '{data: {viewer: {id: "u1", name: "Me", assignedIssues: {nodes: $a}}, comments: {nodes: $c}, issues: {nodes: $i}}}'
}
A10=$(li PRJ-10 2026-11-01T14:25:00.000Z 2026-11-01T14:25:00.000Z u2 "Alice A" u1 Me "created and assigned, no comment")
A11=$(li PRJ-11 2026-10-01T09:00:00.000Z 2026-11-01T14:30:00.000Z u1 Me u1 Me "my old issue, handed back to me" "$(hist 2026-11-01T14:30:00.000Z u4 u1)")
A12=$(li PRJ-12 2026-10-01T09:00:00.000Z 2026-11-01T14:31:00.000Z u3 Me u1 Me "assigned long ago, edited now" "$(hist 2026-10-02T09:00:00.000Z u3 u1)")
A14=$(li PRJ-14 2026-11-01T14:27:00.000Z 2026-11-01T14:27:00.000Z u1 Me u1 Me "own, self-assigned" "$(hist 2026-11-01T14:27:00.000Z u1 u1)")
I10=$(li PRJ-10 2026-11-01T14:25:00.000Z 2026-11-01T14:25:00.000Z u2 "Alice A" u1 Me "created and assigned, no comment")
I13=$(li PRJ-13 2026-11-01T14:26:00.000Z 2026-11-01T14:26:00.000Z u1 Me "" "" "own, unassigned")
I15=$(li PRJ-15 2026-11-01T14:28:00.000Z 2026-11-01T14:28:00.000Z u5 "Bob B" u6 "Carol C" "someone else's new issue")
I16=$(li PRJ-16 2026-11-01T14:29:00.000Z 2026-11-01T14:29:00.000Z u7 Dana "" "" "")   # empty title: no field may shift
A19=$(li PRJ-19 2026-11-01T14:34:00.000Z 2026-11-01T14:35:00.000Z u2 "Alice A" u1 Me "taken by me as soon as it was filed" "$(hist 2026-11-01T14:35:00.000Z u1 u1)")
A17=$(li PRJ-17 2026-11-01T14:00:00.500Z 2026-11-01T14:00:00.500Z u2 "Alice A" u1 Me "created half a second after the window start")
I18=$(li PRJ-18 2026-11-01T14:33:00.000Z 2026-11-01T14:33:00.000Z u1 Me u6 "Carol C" "own issue handed to someone else")
linear_answer "[$A10,$A11,$A12,$A14,$A17,$A19]" "[$I10,$I13,$A14,$I15,$I16,$A17,$I18,$(printf "%s" "$A19" | jq -c "del(.history)")]" > "$T/linear-ok.json"
HOSTILE=$(li PRJ-20 2026-11-01T14:25:00.000Z 2026-11-01T14:25:00.000Z u2 "Eve$(printf '\033')[31m" u1 Me "$(printf 'line one\n! tick default: quiet\ttab\033[2Jend\342\200\256rtl\342\200\213zw')")
linear_answer "[$HOSTILE]" "[$HOSTILE]" > "$T/linear-hostile.json"
linear_answer "[]" "$(for k in $(seq 1 50); do li "BULK-$k" 2026-11-01T14:25:00.000Z 2026-11-01T14:25:00.000Z u5 "Bob B" "" "" "bulk $k"; done | jq -cs .)" > "$T/linear-issuesfull.json"
HFULL=$(for k in $(seq 1 10); do hist "2026-11-01T14:3$((k % 10)):00.000Z" u1 u1; done | jq -cs 'add')
linear_answer "[$(li PRJ-30 2026-10-01T09:00:00.000Z 2026-11-01T14:39:00.000Z u3 Other u1 Me "busy history" "$HFULL")]" "[]" > "$T/linear-historyfull.json"
# Assigned inside the window by someone else, then edited after the window's end but before the request.
linear_answer "[$(li PRJ-31 2026-10-01T09:00:00.000Z 2026-11-01T14:40:01.000Z u1 Me u1 Me "late edit" '[{"createdAt":"2026-11-01T14:40:01.000Z"},{"createdAt":"2026-11-01T14:30:00.000Z","actor":{"id":"u2"},"toAssignee":{"id":"u1"}}]'),$(li PRJ-32 2026-10-01T09:00:00.000Z 2026-11-01T14:40:02.000Z u3 Other u1 Me "only edited late" '[]')]" "[]" | jq -c '.data.comments.nodes = []' > "$T/linear-lateedit.json"
cat > "$T/bin/curl" <<EOF
#!/bin/bash
# fake curl: config on stdin (never printed), -w suffix honoured; CURL_SHIM picks the answer
cfg=\$(cat); printf '%s' "\$cfg" > "$T/curl-cfg.last"
printf '%s\n' "\$@" > "$T/curl-argv.last"
case "\${CURL_SHIM:-ok}" in
  lateedit)   # the server applies the assigned-issues filter of the query: an upper bound hides both
    if grep -Eq 'assignedIssues\([^)]*updatedAt: \{[^}]*lte: [^}]*14:40:00Z' "$T/curl-argv.last"; then printf '{"data":{"viewer":{"id":"u1","name":"Me","assignedIssues":{"nodes":[]}},"comments":{"nodes":[]},"issues":{"nodes":[]}}}'
    else cat "$T/linear-lateedit.json"; fi; printf '\n200' ;;
  ok|hostile|issuesfull|historyfull) cat "$T/linear-\${CURL_SHIM:-ok}.json"; printf '\n200' ;;
  errors) printf '{"data":{"comments":{"nodes":[]}},"errors":[{"message":"EXAMPLE-reflected-key-would-be-here"}]}'; printf '\n200' ;;
  http500) printf '{"message":"upstream"}'; printf '\n500' ;;
  exit28) printf '{"data":{"viewer":{"name":"Me"},"comments":{"nodes":[]}}}'; printf '\n200'; exit 28 ;;
esac
EOF
chmod +x "$T/bin/curl"
# credentials fixtures for the auth section (no secret values needed by the check)
creds() { printf '{"claudeAiOauth":{"expiresAt":%s,"refreshTokenExpiresAt":%s}}\n' "$(( (NOW + 4 * 3600) * 1000 ))" "$(( (NOW + $1 * 3600) * 1000 ))" > "$2"; }
creds 600 "$T/creds-ok.json"; creds 2 "$T/creds-soon.json"
printf 'TICK_REPOS="org/a"\nTICK_PEOPLE="alice"\n' > "$T/mv/personal/tick.conf"

tick() {   # tick [args...]: a tick with the fake gh and pinned clock; TICK_NOW, TICK_CREDS, TICK_LINEAR, TICK_BOTS, GH_SHIM_FAIL pass through
  env -i PATH="$PATH" HOME="$T" TMPDIR="${TICK_TMPDIR:-$T}" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW="${TICK_NOW:-$NOW}" MEGAVIBE_GH="$T/bin/gh" MEGAVIBE_CURL="$T/bin/curl" LINEAR_API_KEY="${TICK_LKEY:-}" \
    TICK_LINEAR_KEY_CMD="${TICK_LINEAR_KEY_CMD:-}" \
    MEGAVIBE_CLAUDE_CREDENTIALS="${TICK_CREDS:-$T/creds-ok.json}" MEGAVIBE_USAGE_FILE="$T/none.jsonl" MEGAVIBE_CODEX_HOME="$T/nocodex" \
    MEGAVIBE_TICK_CONF="${TICK_CONF:-$T/mv/personal/tick.conf}" TICK_LINEAR="${TICK_LINEAR:-}" TICK_BOTS="${TICK_BOTS:-}" GH_SHIM_FAIL="${GH_SHIM_FAIL:-0}" GH_SHIM_PAGES="${GH_SHIM_PAGES:-0}" GH_SHIM_RRNUM="${GH_SHIM_RRNUM:-0}" GH_SHIM_MANY="${GH_SHIM_MANY:-0}" CURL_SHIM="${CURL_SHIM:-ok}" \
    bash "$REPO/scripts/tick.sh" "$@" 2>&1
}

# --- first tick: the 40-minute default window ------------------------------
o=$(tick)
check "first line: eight items need action ($(printf '%s' "$o" | head -1))" '[ "$(printf "%s" "$o" | head -1)" = "tick default: NEEDS ACTION (8) | window 2026-11-01T14:00:00Z..2026-11-01T14:40:00Z" ]'
check "a review inside the window on a PR touched after the cutoff is found; the PR line itself is not" '[[ "$o" == *"! review #11 approved by alice 14:30Z: "* ]] && [[ "$o" != *"PR #11"* ]]'
check "a comment whose account is gone (user null) is listed as such and breaks nothing" '[[ "$o" == *"  comment by (no account) 14:11Z https://example.test/pr/7#c9: ghost account"* ]] && [[ "$o" == *"#c1"* ]]'
check "auth line, fine" '[[ "$o" == *"auth: access token 4.0 h, refresh token 600.0 h (ok for the next 12 h)"* ]] && [[ "$o" != *"! auth"* ]]'
check "usage line without readings says so" '[[ "$o" == *"usage: Claude: no reading | Codex: no reading"* ]]'
check "review request listed" '[[ "$o" == *"  RR #7 fix: the frame keeps its picture  (review requested from you)"* ]]'
check "unwatched repo's review request not listed" '[[ "$o" != *"#3"* ]]'
check "PR by a watched person is marked, author named" '[[ "$o" == *"! PR #7 open (author alice) updated 14:30Z: fix: the frame keeps its picture"* ]]'
check "own PR left out" '[[ "$o" != *"#9"* ]]'
check "comment stamped exactly at the mark belongs to this tick, multibyte intact" '[[ "$o" == *"comment by bob 14:40Z https://example.test/pr/7#c4: at the mark: Grüße"* ]]'
check "comment one second after the mark is not in this window" '[[ "$o" != *"#c5"* ]]'
check "bot PR and bot comment left out" '[[ "$o" != *"[bot]"* ]]'
check "PR outside the window left out" '[[ "$o" != *"#8"* ]]'
check "review by a watched person, body on one line" '[[ "$o" == *"! review #7 approved by alice 14:31Z: Looks good now"* ]]'
check "own review and pre-window review left out" '[[ "$o" != *"mine"* ]] && [[ "$o" != *"carol"* ]]'
check "issue comment by someone else, unmarked" '[[ "$o" == *"  comment by bob 14:10Z https://example.test/pr/7#c1: Could you look at the P1?"* ]]'
check "pre-window comment left out" '[[ "$o" != *"too old"* ]]'
check "review comment by a watched person, marked" '[[ "$o" == *"! comment by alice 14:15Z https://example.test/pr/7#r1: line 12: off by one"* ]]'
check "no linear section unless switched on" '[[ "$o" != *"linear"* ]]'
check "the tick marked its window" '[ "$(cat "$T/mv/tick/default.last" 2>/dev/null)" = "$NOW" ]'
check "the gh login was cached" '[ "$(cat "$T/mv/tick/gh-user" 2>/dev/null)" = me ]'

# --- second tick 30 minutes later: window starts where the first one marked --
o=$(TICK_NOW=$((NOW + 1800)) tick)
check "second tick: the review request, the one-second-after comment and the PR touched after the cutoff ($(printf '%s' "$o" | head -1))" '[ "$(printf "%s" "$o" | head -1)" = "tick default: NEEDS ACTION (3) | window 2026-11-01T14:40:00Z..2026-11-01T15:10:00Z" ] && [[ "$o" == *"PR #11"* ]]'
check "second tick: the at-the-mark comment is not repeated, the later one appears once" '[[ "$o" != *"#c4"* ]] && [[ "$o" == *"#c5"* ]]'
check "second tick: nothing repeated" '[[ "$o" != *"PR #7"* ]] && [[ "$o" != *"#c1"* ]]'
check "second tick: marked again" '[ "$(cat "$T/mv/tick/default.last")" = "$((NOW + 1800))" ]'

# --- options ----------------------------------------------------------------
rm -f "$T/mv/tick/default.last" "$T/mv/tick/default.pending"   # back to a first-run window for the option checks (an EMPTY mark would now count as corrupt)
o=$(tick --name dry --no-mark)
check "--no-mark leaves no state" '[ ! -e "$T/mv/tick/dry.last" ] && [[ "$o" == "tick dry: NEEDS ACTION (8)"* ]]'
o=$(tick --no-mark --since 2026-11-01T14:29:00Z)
check "--since ISO narrows the window ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (5) | window 2026-11-01T14:29:00Z.."* ]] && [[ "$o" != *"#c1"* ]]'
o=$(tick --no-mark --since $((NOW - 60)))
check "--since epoch: one minute window, the review request and the at-the-mark comment" '[[ "$o" == "tick default: NEEDS ACTION (2)"* ]]'
o=$(tick --no-mark --since tomorrow)
check "bad --since: exit 2" '[[ "$o" == *"--since takes"* ]]'
o=$(TICK_CREDS="$T/creds-soon.json" tick --no-mark)
check "login about to expire: counted and marked ! ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (9)"* ]] && [[ "$o" == *"! auth: access token 4.0 h, refresh token 2.0 h -> REFRESH TOKEN EXPIRES INSIDE 12 h"* ]]'
o=$(env -i PATH="$PATH" HOME="$T" MEGAVIBE_GH="$T/nowhere/gh" MEGAVIBE_HOME="$T/mv" MEGAVIBE_NOW=$NOW MEGAVIBE_CLAUDE_CREDENTIALS="$T/creds-ok.json" MEGAVIBE_USAGE_FILE="$T/none.jsonl" MEGAVIBE_CODEX_HOME="$T/nocodex" bash "$REPO/scripts/tick.sh" --no-mark 2>&1)
check "no gh: reported, INCOMPLETE, not quiet" '[[ "$o" == "tick default: NEEDS ACTION (1), INCOMPLETE"* ]] && [[ "$o" == *"! github: gh is not installed"* ]]'
o=$(TICK_CONF="$T/none.conf" tick --no-mark)
check "no repos anywhere and Linear off: nothing to watch is an action item" '[[ "$o" == "tick default: NEEDS ACTION (1) |"* ]] && [[ "$o" == *"! github: nothing to watch"* ]]'
o=$(TICK_CONF="$T/none.conf" tick --no-mark org/a)
check "repos from arguments, nobody marked" '[[ "$o" == *"  PR #7 open (author alice)"* ]] && [[ "$o" != *"! PR"* ]]'
mkdir -p "$T/mv2/personal"; cp "$T/mv/personal/tick.conf" "$T/mv2/personal/"
o=$(env -i PATH="$PATH" HOME="$T" GH_SHIM_FAIL=1 MEGAVIBE_HOME="$T/mv2" MEGAVIBE_NOW=$NOW MEGAVIBE_GH="$T/bin/gh" MEGAVIBE_CLAUDE_CREDENTIALS="$T/creds-ok.json" MEGAVIBE_USAGE_FILE="$T/none.jsonl" MEGAVIBE_CODEX_HOME="$T/nocodex" bash "$REPO/scripts/tick.sh" --no-mark 2>&1)
check "gh cannot identify you: reported once, nothing else called ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (1)"* ]] && [[ "$o" == *"! github: gh cannot reach GitHub as you"* ]] && [[ "$o" != *"PR #7"* ]]'
rm -f "$T/mv/tick/default.last"
o=$(GH_SHIM_FAIL=comments tick)
check "a failed call: reported, first line INCOMPLETE, the rest still listed ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (5), INCOMPLETE"* ]] && [[ "$o" == *"incomplete: issues comments org/a (page 1) failed (gh exit 1"* ]] && [[ "$o" == *"PR #7"* ]]'
check "a failed call keeps the window (no mark written) and records its start" '[ ! -s "$T/mv/tick/default.last" ] && [ "$(cat "$T/mv/tick/default.pending")" = "$((NOW - 2400))" ]'
o=$(TICK_NOW=$((NOW + 1800)) tick)
check "the next successful tick starts where the failed one started ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (10) | window 2026-11-01T14:00:00Z..2026-11-01T15:10:00Z"* ]] && [ "$(cat "$T/mv/tick/default.last")" = "$((NOW + 1800))" ] && [ ! -e "$T/mv/tick/default.pending" ]'
rm -f "$T/mv/tick/default.last"
o=$(TICK_TMPDIR="$T/nowhere" tick)
check "no scratch file possible: nothing checked, INCOMPLETE, no mark ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (1), INCOMPLETE"* ]] && [[ "$o" == *"no scratch file for failure tracking"* ]] && [[ "$o" != *"PR #7"* ]] && [ ! -s "$T/mv/tick/default.last" ]'
o=$(GH_SHIM_PAGES=1 tick --no-mark --since $((NOW - 2400)))
check "a full first page fetches the second; past 30 PRs the reviews are listed as unchecked, no INCOMPLETE ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (107) | window"* ]] && [[ "$o" == *"PR #1000"* ]] && [[ "$o" == *"more lines in this repo: see"* ]] && [[ "$o" != *"PR #1099"* ]] && [[ "$o" == *"reviews not checked on 74 more updated PRs: #1030"* ]] && [[ "$o" != *"truncated"* ]]'
o=$(TICK_LINEAR=1 tick --no-mark)
check "linear on without a key: a misconfiguration, INCOMPLETE" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"! linear: switched on but no key"* ]]'
o=$(TICK_LINEAR=1 TICK_LKEY='EXAMPLE-k"e\y' tick --no-mark --since $((NOW - 2400)))
check "linear comment listed, viewer left out by id, a same-named other person kept, millisecond stamp read" '[[ "$o" == *"  PRJ-1 by Alice A 14:20Z https://linear.test/c1: please check"* ]] && [[ "$o" == *"PRJ-2 by Me 14:21Z"* ]] && [[ "$o" != *"PRJ-3"* ]]'
check "the key reaches curl escaped on stdin, never in argv" '[ "$(cat "$T/curl-cfg.last")" = "header = \"Authorization: EXAMPLE-k\\\"e\\\\y\"" ]'
check "the key is nowhere in the report" '[[ "$o" != *"EXAMPLE-k"* ]]'
o=$(TICK_LINEAR=1 TICK_LKEY=EXAMPLE-key tick --no-mark --since $((NOW - 2400)))
check "an issue created and assigned to you by someone else, with no comment, is listed and marked" '[[ "$o" == *"! PRJ-10 issue assigned to you 14:25Z [Todo] by Alice A, assignee you https://linear.test/PRJ-10: created and assigned, no comment"* ]]'
check "the same issue from both lists is listed once" '[ "$(printf "%s\n" "$o" | grep -c "PRJ-10 ")" = 1 ]'
check "an old issue assigned to you in the window by someone else is marked, even when you created it" '[[ "$o" == *"! PRJ-11 issue assigned to you 14:30Z"* ]]'
check "an assigned issue only edited in the window is listed, not marked" '[[ "$o" == *"  PRJ-12 issue updated 14:31Z [Todo] by Me, assignee you"* ]]'
check "own issues assigned to nobody else are not listed" '[[ "$o" != *"PRJ-13"* ]] && [[ "$o" != *"PRJ-14"* ]]'
check "someone else'\''s new issue for another person is listed, not marked" '[[ "$o" == *"  PRJ-15 issue created 14:28Z [Todo] by Bob B, assignee Carol C https://linear.test/PRJ-15: "* ]]'
check "an unassigned issue by an unwatched person, with an empty title, is listed whole, not marked" '[[ "$o" == *"  PRJ-16 issue created 14:29Z [Todo] by Dana, assignee nobody https://linear.test/PRJ-16: -"* ]]'
check "a millisecond stamp just after the window start counts as created in the window" '[[ "$o" == *"! PRJ-17 issue assigned to you 14:00Z"* ]]'
check "a teammate's new issue you assigned to yourself is listed, not marked" '[[ "$o" == *"  PRJ-19 issue created 14:34Z [Todo] by Alice A, assignee you"* ]]'
check "your own issue assigned to someone else is listed, not marked" '[[ "$o" == *"  PRJ-18 issue created 14:33Z [Todo] by Me, assignee Carol C"* ]]'
printf 'TICK_LINEAR=1\nTICK_LINEAR_PEOPLE="Dana"\n' > "$T/linear-only.conf"
o=$(TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lonly --since $((NOW - 2400)))
check "Linear only: two comments, three assigned issues and one issue by a watched person count ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick lonly: NEEDS ACTION (6) |"* ]] && [[ "$o" == *"! PRJ-16 issue created 14:29Z [Todo] by Dana, assignee nobody https://linear.test/PRJ-16: -"* ]]'
o=$(TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lonly)
check "a complete Linear tick advances the window" '[[ "$o" != *"INCOMPLETE"* ]] && [ "$(cat "$T/mv/tick/lonly.last")" = "$NOW" ]'
o=$(CURL_SHIM=hostile TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lhostile --no-mark --since $((NOW - 2400)))
check "hostile issue text: one line, no control characters, no forged header ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick lhostile: NEEDS ACTION (3) |"* ]] && [ "$(printf "%s\n" "$o" | grep -c "PRJ-20")" = 1 ] && [ "$(printf "%s\n" "$o" | grep -c "^! tick")" = 0 ] && ! printf "%s" "$o" | LC_ALL=C grep -q "$(printf "\033")" && [[ "$o" == *"line one ! tick default: quiet tab [2Jend rtl zw"* ]]'
o=$(CURL_SHIM=issuesfull TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lissuesfull)
check "linear issuesfull: INCOMPLETE, said so, window kept" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"incomplete: 50 or more issues created in the window; window kept"* ]] && [ ! -e "$T/mv/tick/lissuesfull.last" ] && [ "$(cat "$T/mv/tick/lissuesfull.pending")" = "$((NOW - 2400))" ]'
o=$(CURL_SHIM=historyfull TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lhistoryfull)
check "a busy assigned issue whose history was not read to the assignment is marked for a look by hand, and the window moves ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick lhistoryfull: NEEDS ACTION (3) |"* ]] && [[ "$o" == *"! PRJ-30 issue assigned to you, history longer than read (check who assigned it by hand)"* ]] && [ "$(cat "$T/mv/tick/lhistoryfull.last")" = "$NOW" ]'
o=$(CURL_SHIM=lateedit TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name llate)
check "an assignment in the window is reported even when the issue was edited after its end; a mere late edit waits" '[[ "$o" == "tick llate: NEEDS ACTION (1) |"* ]] && [[ "$o" == *"! PRJ-31 issue assigned to you "* ]] && [[ "$o" != *"PRJ-32"* ]]'
o=$(CURL_SHIM=lateedit TICK_NOW=$((NOW + 1800)) TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name llate)
check "the next tick lists the late edit once and does not repeat the assignment" '[[ "$o" == "tick llate: quiet"* ]] && [[ "$o" != *"PRJ-31"* ]] && [[ "$o" == *"  PRJ-32 issue updated "* ]]'
o=$(CURL_SHIM=http500 TICK_CONF="$T/linear-only.conf" TICK_LKEY=EXAMPLE-key tick --name lfail)
check "a failing Linear call keeps the window" '[[ "$o" == *"! linear: query failed"* ]] && [ ! -e "$T/mv/tick/lfail.last" ] && [ "$(cat "$T/mv/tick/lfail.pending")" = "$((NOW - 2400))" ]'
for mode in errors http500 exit28; do
  o=$(CURL_SHIM=$mode TICK_LINEAR=1 TICK_LKEY=EXAMPLE-key tick --since $((NOW - 2400)))
  check "linear $mode: INCOMPLETE, fixed diagnostic, no reflected text, no mark" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"! linear: query failed (curl exit"* ]] && [[ "$o" != *"reflected"* ]] && [ ! -s "$T/mv/tick/default.last" ]'
done
cat > "$T/bin/linear-key" <<'EOF'
#!/bin/bash
case "$1" in
  ok)
    if read -r input; then exit 1; fi
    printf ' EXAMPLE-command-key\n%*sEXAMPLE-past-limit\n' 200 ''
    ;;
  fail) echo EXAMPLE-command-stdout; echo EXAMPLE-command-stderr >&2; exit 1 ;;
  empty) : ;;
  flood) exec yes EXAMPLE-flood ;;
  timeout) sleep 30 & echo "$!" > "$HOME/key-command.pid"; wait ;;
esac
EOF
chmod +x "$T/bin/linear-key"
printf ' EXAMPLE-file-key\n' > "$T/linear-key"
cp "$T/mv/personal/tick.conf" "$T/key-file.conf"
printf 'TICK_LINEAR_KEY_FILE="%s"\n' "$T/linear-key" >> "$T/key-file.conf"
key_conf() {
  cp "$T/key-file.conf" "$T/key-command.conf"
  printf 'TICK_LINEAR_KEY_CMD="exec \\"%s\\" %s"\n' "$T/bin/linear-key" "$1" >> "$T/key-command.conf"
}
key_conf ok
o=$(TICK_CONF="$T/key-command.conf" TICK_LINEAR=1 GH_SHIM_MANY=1 tick --name key-success --no-mark --since $((NOW - 2400)) <<< 'unexpected stdin')
check "key command wins over the file, trims stdout to 200 bytes, and supplies curl via stdin" '[[ "$o" == *"PRJ-1"* ]] && [ "$(cat "$T/curl-cfg.last")" = "header = \"Authorization: EXAMPLE-command-key\"" ] && ! grep -Fq "EXAMPLE-command-key" "$T/curl-argv.last"'
check "key command output stays out of both reports" '[[ "$o" != *"EXAMPLE-command-key"* ]] && [ -s "$T/mv/tick/key-success.report" ] && ! grep -Fq "EXAMPLE-command-key" "$T/mv/tick/key-success.report"'
o=$(TICK_CONF="$T/key-file.conf" TICK_LINEAR=1 tick --no-mark)
check "without a key command, curl receives the file key" '[[ "$o" == *"PRJ-1"* ]] && [ "$(cat "$T/curl-cfg.last")" = "header = \"Authorization: EXAMPLE-file-key\"" ]'
for mode in fail empty flood timeout; do
  key_conf "$mode"
  printf 'TICK_LINEAR_KEY_CMD_TIMEOUT=1\n' >> "$T/key-command.conf"
  rm -f "$T/curl-cfg.last"
  start=$SECONDS
  o=$(TICK_CONF="$T/key-command.conf" TICK_LINEAR=1 tick --name "key-$mode")
  check "key command $mode reports one failure, keeps the window, and skips curl" '[[ "$o" == "tick key-$mode: NEEDS ACTION (9), INCOMPLETE"* ]] && [[ "$o" == *"! linear: incomplete: linear key command failed; not checked, window kept"* ]] && [[ "$o" != *"EXAMPLE-command-"* && "$o" != *"$T/bin/linear-key"* ]] && [ ! -e "$T/curl-cfg.last" ] && [ ! -e "$T/mv/tick/key-$mode.last" ] && [ "$(cat "$T/mv/tick/key-$mode.pending")" = "$((NOW - 2400))" ]'
  if [ "$mode" = timeout ]; then
    check "key command times out promptly and leaves no sleeping child" '[ "$((SECONDS - start))" -lt 10 ] && [ -s "$T/key-command.pid" ] && ! kill -0 "$(cat "$T/key-command.pid")" 2>/dev/null'
  fi
done
# an interrupted tick stops the key command and removes its private directory
key_conf timeout; mkdir -p "$T/ktmp"; rm -f "$T/key-command.pid"
( TICK_TMPDIR="$T/ktmp" TICK_CONF="$T/key-command.conf" TICK_LINEAR=1 tick --name key-int >/dev/null ) &
bg=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/key-command.pid" ] && break; sleep 0.25; done
tp=$(pgrep -P "$bg" -f 'tick.sh' | head -1); [ -n "$tp" ] || tp=$(pgrep -f 'tick.sh --name key-int' | head -1)
[ -n "$tp" ] && kill -TERM "$tp" 2>/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do kill -0 "$(cat "$T/key-command.pid")" 2>/dev/null || break; sleep 0.25; done
wait "$bg" 2>/dev/null
check "an interrupted tick stops the key command and leaves no key directory" '[ -n "$tp" ] && ! kill -0 "$(cat "$T/key-command.pid")" 2>/dev/null && [ -z "$(ls -A "$T/ktmp" 2>/dev/null | grep tick-key)" ]'
o=$(TICK_CONF="$T/key-file.conf" TICK_LINEAR=1 TICK_LINEAR_KEY_CMD="touch '$T/env-command-ran'" tick --no-mark)
check "an inherited key command is ignored" '[ ! -e "$T/env-command-ran" ] && [ "$(cat "$T/curl-cfg.last")" = "header = \"Authorization: EXAMPLE-file-key\"" ]'
printf 'TICK_LINEAR_KEY_CMD="touch \\"%s\\"; exit 1"\n' "$T/conf-command-ran" >> "$T/key-command.conf"
o=$(TICK_CONF="$T/key-command.conf" TICK_LINEAR=1 TICK_LKEY=EXAMPLE-env-key tick --no-mark)
check "LINEAR_API_KEY wins without running the configured command" '[ ! -e "$T/conf-command-ran" ] && [ "$(cat "$T/curl-cfg.last")" = "header = \"Authorization: EXAMPLE-env-key\"" ]'
o=$(TICK_BOTS=1 tick --no-mark --since $((NOW - 2400)))
check "TICK_BOTS=1 lists bot activity" '[[ "$o" == *"linkbot[bot]"* ]]'
o=$(tick --no-mark --since $((NOW - 2400)) org/a nodash)
check "a malformed repo name is a reported misconfiguration, the good repo still checked" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"! github nodash: not of the form org/repo"* ]] && [[ "$o" == *"PR #7"* ]]'

# --- round-4 cases: cut lines keep nothing, state failures, pending vs last, reset, names, search groups --
rm -f "$T/mv/tick/default.last" "$T/mv/tick/default.pending"
o=$(GH_SHIM_MANY=1 tick)
check "70 comments: all counted, 60 lines shown, the rest in the report file, window advanced ($(printf '%s' "$o" | head -1))" '[[ "$o" == "tick default: NEEDS ACTION (75) | window"* ]] && [[ "$o" == *"more lines in this repo: see $T/mv/tick/default.report"* ]] && [ "$(grep -c "bulk comment" "$T/mv/tick/default.report")" = 70 ] && [ "$(cat "$T/mv/tick/default.last")" = "$NOW" ] && [ ! -e "$T/mv/tick/default.pending" ]'
mkdir -p "$T/mv3/personal" "$T/mv3/tick"; cp "$T/mv/personal/tick.conf" "$T/mv3/personal/"; chmod 555 "$T/mv3/tick"
o=$(env -i PATH="$PATH" HOME="$T" TMPDIR="$T" MEGAVIBE_HOME="$T/mv3" MEGAVIBE_NOW=$NOW MEGAVIBE_GH="$T/bin/gh" MEGAVIBE_CLAUDE_CREDENTIALS="$T/creds-ok.json" MEGAVIBE_USAGE_FILE="$T/none.jsonl" MEGAVIBE_CODEX_HOME="$T/nocodex" bash "$REPO/scripts/tick.sh" 2>&1)
chmod 755 "$T/mv3/tick"
check "unwritable state dir: reported, INCOMPLETE, no mark ($(printf '%s' "$o" | head -1))" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"! state: cannot record the window start"* ]] && [ ! -e "$T/mv3/tick/default.last" ]'
printf '%s\n' "$((NOW - 600))" > "$T/mv/tick/default.last"; printf '%s\n' "$((NOW - 2400))" > "$T/mv/tick/default.pending"
o=$(tick)
check "an older pending start beats a newer mark ($(printf '%s' "$o" | head -1); state: $(ls "$T/mv/tick" | tr '\n' ' '))" '[[ "$o" == *"| window 2026-11-01T14:00:00Z..2026-11-01T14:40:00Z"* ]] && [ ! -e "$T/mv/tick/default.pending" ] && [ "$(cat "$T/mv/tick/default.last")" = "$NOW" ]'
o=$(GH_SHIM_FAIL=comments TICK_NOW=$((NOW + 1800)) tick)
check "a failed tick writes the pending start before polling (the mark stays) ($(printf '%s' "$o" | head -1))" '[ "$(cat "$T/mv/tick/default.pending")" = "$NOW" ] && [ "$(cat "$T/mv/tick/default.last")" = "$NOW" ]'
o=$(TICK_NOW=$((NOW + 3600)) tick --since $((NOW - 2400)))
check "--since never moves the marks" '[ "$(cat "$T/mv/tick/default.pending")" = "$NOW" ] && [ "$(cat "$T/mv/tick/default.last")" = "$NOW" ]'
o=$(TICK_NOW=$((NOW + 100)) tick --reset)
check "--reset abandons the unfinished span ($o)" '[[ "$o" == "tick default: window reset; the next tick starts at 2026-11-01T14:41:40Z" ]] && [ ! -e "$T/mv/tick/default.pending" ] && [ "$(cat "$T/mv/tick/default.last")" = "$((NOW + 100))" ]'
o=$(tick --name "my proj" --no-mark --since $((NOW - 2400)))
check "a name with a space is sanitised, not replaced by default" '[[ "$o" == "tick my_proj: "* ]]'
o=$(GH_SHIM_RRNUM=1 tick --no-mark --since $((NOW - 2400)))
check "a review-request row with a numeric title is still listed" '[[ "$o" != *"INCOMPLETE"* ]] && [[ "$o" == *"RR #7 12345  (review requested from you)"* ]]'
o=$(tick --no-mark --since $((NOW - 2400)) org/a org/b org/c org/d org/e org/f org/g org/h org/i org/j org/k org/l)
check "twelve repos: the review-request search runs in groups of five, nothing incomplete ($(printf '%s' "$o" | head -1))" '[[ "$o" != *"INCOMPLETE"* ]] && [[ "$o" == *"RR #7"* ]] && [[ "$o" == *"github org/l: nothing new"* ]]'
o=$(tick --no-mark --since $((NOW - 2400)) 2>&1 >/dev/null)
check "no shell errors on stderr" '[ -z "$o" ]'
# round-5 cases: unreadable state, long repo names, dry-run report, missing operands
printf '%s\n' "$((NOW - 7200))" > "$T/mv/tick/default.last"; chmod 000 "$T/mv/tick/default.last"
o=$(tick)
chmod 644 "$T/mv/tick/default.last"
check "an unreadable mark: reported, INCOMPLETE, nothing marked ($(printf '%s' "$o" | head -1))" '[[ "$o" == *", INCOMPLETE |"* ]] && [[ "$o" == *"! state: cannot read $T/mv/tick/default.last"* ]] && [ "$(cat "$T/mv/tick/default.last")" = "$((NOW - 7200))" ] && [ ! -e "$T/mv/tick/default.pending" ]'
printf 'garbage\n' > "$T/mv/tick/default.last"
o=$(tick)
check "a corrupt mark: reported, nothing marked" '[[ "$o" == *"! state: cannot read"* ]] && [ "$(cat "$T/mv/tick/default.last")" = garbage ]'
rm -f "$T/mv/tick/default.last"
long=""; for i in 1 2 3 4 5 6; do long="$long org/a-very-long-repository-name-number-$i-with-many-characters-in-it"; done
o=$(tick --no-mark --since $((NOW - 2400)) org/a $long)
check "long repository names: the search is split by query length, nothing incomplete ($(printf '%s' "$o" | head -1))" '[[ "$o" != *"INCOMPLETE"* ]] && [[ "$o" == *"RR #7"* ]]'
o=$(GH_SHIM_MANY=1 tick --no-mark --since $((NOW - 2400)))
check "a dry run with cut lines still writes the report it points at" '[[ "$o" == *"more lines in this repo: see $T/mv/tick/default.report"* ]] && [ "$(grep -c "bulk comment" "$T/mv/tick/default.report")" = 70 ]'
o=$(tick --name 2>&1); rc=$?
check "a missing option value is refused" '[[ "$o" == *"--name needs a value"* ]]'

# A running session whose launcher session ended is an action item (the hook line carries pids only).
mkdir -p "$T/.claude/sessions" "$T/mv/launches"
sleep 120 >/dev/null 2>&1 & OP=$!
jq -n --argjson pid "$OP" --argjson ms "$(( (NOW - 600) * 1000 ))" '{pid: $pid, sessionId: "orph-1", name: "orphanhelper", cwd: "/x", status: "idle", startedAt: $ms}' > "$T/.claude/sessions/$OP.json"
jq -n --argjson pid "$OP" --argjson at "$(( NOW - 600 ))" '{pid: $pid, launcher: "megavibe", parentSessionId: "ended-parent", parentPid: null, parentCwd: null, startedAt: $at}' > "$T/mv/launches/$OP.json"
o=$(tick --no-mark)
check "an orphaned session is an action item, by pid, without its name" '[[ "$o" == *"! sessions: 1 running session(s) have a launcher that ended or cannot be found (pids: $OP)"* ]] && [[ "$o" != *orphanhelper* ]]'
kill "$OP" 2>/dev/null
o=$(tick --no-mark)
check "no orphan: no sessions line" '[[ "$o" != *"sessions:"* ]]'

printf 'passed=%s failed=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
