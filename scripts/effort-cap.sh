#!/usr/bin/env bash
# effort-cap.sh claude|codex [EFFORT]: MEGAVIBE_EFFORT_CAP (low, medium or high), an opt-in ceiling on the
# reasoning effort of megavibe's headless workers. Prints the cap when EFFORT is above it, with one line on
# stderr, and nothing otherwise: the caller keeps its own effort on any answer but the cap itself.
# Without EFFORT, codex means the default saved in its config. A provider in its end-of-window sprint
# (usage-route.sh sprint) is not capped. Callers run this only when the variable is set. It is read from the
# environment, which Claude Code fills from the settings' env blocks. Claude sessions themselves do not use
# it: Claude Code's own maxEffortLevel setting caps those.
set -u
provider=${1:?usage: effort-cap.sh claude|codex [EFFORT]} effort=${2:-} cap=${MEGAVIBE_EFFORT_CAP:-}
case "$cap" in
  low|medium|high) ;;
  ''|0) exit 0 ;;
  *) echo "effort cap: MEGAVIBE_EFFORT_CAP is not low, medium or high; ignored" >&2; exit 0 ;;
esac
config="${CODEX_HOME:-$HOME/.codex}/config.toml"
if [ -z "$effort" ] && [ "$provider" = codex ] && [ -f "$config" ]; then
  effort=$(awk '   # the top level of the file; current Codex has no profiles any more
    /^[ \t]*\[/ { exit }
    sub(/^[ \t]*model_reasoning_effort[ \t]*=[ \t]*/, "") && match($0, /^("[^"]*"|\047[^\047]*\047)/) { print substr($0, 2, RLENGTH - 2) }' "$config")
fi
case "$cap:$effort" in low:medium|low:high|medium:high|*:xhigh|*:max|*:ultra) ;; *) exit 0 ;; esac
row=$(MEGAVIBE_ROUTER_PROVIDER=$provider perl -e 'alarm 10; exec @ARGV' bash "$(dirname "$0")/usage-route.sh" sprint 2>/dev/null)
case "$row" in "$provider|sprint|"*) exit 0 ;; esac
echo "effort cap: $provider runs at $cap instead of $effort (MEGAVIBE_EFFORT_CAP)" >&2
echo "$cap"
