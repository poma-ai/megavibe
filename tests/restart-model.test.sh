#!/bin/bash
# Offline argv regressions with a scratch installation and fake Claude and tmux.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
python3 - "$REPO" <<'PY'
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

repo = Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix="megavibe-model-") as temporary:
    root = Path(temporary).resolve()
    home = root / "home"
    install = home / ".megavibe"
    config = home / ".claude"
    project = root / "project"
    binaries = root / "bin"
    for path in (install / "scripts", config / "sessions", project, binaries):
        path.mkdir(parents=True)

    def script(path, body):
        path.write_text("#!/bin/bash\nset -euo pipefail\n" + body)
        path.chmod(0o755)

    launcher = install / "megavibe"
    shutil.copy2(repo / "megavibe", launcher)
    shutil.copy2(repo / "scripts/restart.sh", install / "scripts/restart.sh")
    shutil.copy2(repo / "scripts/megavibe-node.sh", install / "scripts/megavibe-node.sh")
    launcher.chmod(0o755)
    (binaries / "megavibe").symlink_to(launcher)
    (config / "CLAUDE.md").write_text("<!-- megavibe-v3 -->\n")
    (install / ".last-update-check").write_text(str(int(time.time())))
    (install / "version").write_text("fixture\n")
    script(install / "init.sh", 'mkdir -p .agent/LOGS\n')
    script(install / "scripts/usage-route.sh", '''
echo called >> "$FIXTURE/router-calls"
printf '%s\n' "${ROUTE_RESULT:-normal|||}"
''')
    # Keep every external service offline, including the restart update check.
    script(binaries / "curl", 'echo fixture\n')
    for tool in ("git", "npm", "codex", "gemini", "poma-memory", "launchctl"):
        script(binaries / tool, 'exit 1\n')
    script(binaries / "ps", '''
case "$*" in
  '-o ppid= -p '*) echo "${MEGAVIBE_RESTART_WRAPPER_PID:-1}" ;;
  *) exit 0 ;;
esac
''')
    script(binaries / "uuidgen", shlex.quote(sys.executable) + " -c 'import uuid; print(uuid.uuid4())'\n")
    script(binaries / "scutil", 'echo fixture\n')
    script(binaries / "tmux", '''
case "$1" in
  new-window)
    shift
    while [ "$1" != env ]; do
      if [ "$1" = -c ]; then cd "$2"; fi
      shift
    done
    "$@" > "$FIXTURE/window-output" 2>&1
    printf '@1 1\n' ;;
  has-session|list-windows|set-option) exit 0 ;;
  *) exit 1 ;;
esac
''')
    script(binaries / "claude", '''
case "${1:-}" in
  auth) echo '{"loggedIn":true,"authMethod":"oauth_token","subscriptionType":"max"}'; exit 0 ;;
  mcp) exit 0 ;;
esac
jq -nc --args '$ARGS.positional' -- "$@" >> "$FIXTURE/argv.jsonl"
if [ "${RESTART_CASE:-0}" = 1 ]; then
  jq -nc --arg s "$SESSION" '{sessionId:$s}' > "$CLAUDE_CONFIG_DIR/sessions/$$.json"
  if [ -z "${MEGAVIBE_RESTART_PICKUP:-}" ]; then
    bash "$MEGAVIBE_HOME/scripts/restart.sh" request "$SESSION" > /dev/null
    bash "$MEGAVIBE_HOME/scripts/restart.sh" capture "$SESSION"
    if [ "${LOOP_RESTART:-0}" = 1 ]; then chmod -x "$MEGAVIBE_HOME/megavibe"; fi
  else
    bash "$MEGAVIBE_HOME/scripts/restart.sh" show "$SESSION" > /dev/null
  fi
fi
''')
    env = {
        "HOME": str(home), "MEGAVIBE_HOME": str(install),
        "CLAUDE_CONFIG_DIR": str(config), "FIXTURE": str(root),
        "PATH": str(binaries) + os.pathsep + os.environ["PATH"],
        "MEGAVIBE_STYLE": "0", "MEGAVIBE_SCRATCH_FOLLOWS_PROJECT": "0",
        "MEGAVIBE_NODE_TEST_BIN": str(binaries),
        "MEGAVIBE_NODE_TEST_RESUME_SECS": "0",
        "SESSION": str(uuid.uuid4()),
    }
    argv_file = root / "argv.jsonl"
    router_calls = root / "router-calls"
    base = ["--dangerously-skip-permissions", "--remote-control"]

    def run(args=(), entry=launcher, extra=None):
        argv_file.write_text("")
        router_calls.write_text("")
        launcher.chmod(0o755)
        result = subprocess.run(
            ["/bin/bash", str(entry), *args], cwd=project,
            env=dict(env, **(extra or {})), stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30,
        )
        assert result.returncode == 0, result.stdout
        calls = [json.loads(line) for line in argv_file.read_text().splitlines()]
        assert calls, result.stdout
        return calls

    def no_defaults(args):
        assert not any(a in ("--model", "--effort") or
                       a.startswith(("--model=", "--effort=")) for a in args), args

    assert run() == [base]
    assert run(extra={"ROUTE_RESULT": "over|sonnet|low|fixture"}) == [
        base + ["--model", "sonnet", "--effort", "low"]]
    assert run(extra={"MEGAVIBE_ROUTER": "0", "ROUTE_RESULT": "over|sonnet|low|fixture"}) == [base]
    print("PASS default and routed fresh launches")

    for args in (["--resume", env["SESSION"]], ["--resume"],
                 ["--resume=" + env["SESSION"]], ["-r", env["SESSION"]],
                 ["--continue"], ["-c"]):
        calls = run(args, extra={"ROUTE_RESULT": "over|sonnet|low|fixture"})
        assert calls == [base + args], calls
        no_defaults(calls[0])
        assert not router_calls.read_text()
    print("PASS resume and continue skip automatic model and effort routing")

    for flags in (["--model", "opus"], ["--effort", "high"],
                  ["--model=opus", "--effort=high"]):
        args = ["--resume", env["SESSION"], *flags]
        assert run(args, extra={"ROUTE_RESULT": "over|sonnet|low|fixture"}) == [base + args]
    print("PASS explicit model and effort on the resume command line")

    for loop in ("0", "1"):
        for flags in ([], ["--model", "opus", "--effort", "high"],
                      ["--resume", env["SESSION"], "--model", "opus", "--effort", "high"]):
            calls = run(flags, extra={"RESTART_CASE": "1", "LOOP_RESTART": loop,
                                     "ROUTE_RESULT": "over|sonnet|low|fixture"})
            expected = flags or ["--model", "sonnet", "--effort", "low"]
            assert calls == [base + expected, base + ["--resume", env["SESSION"]]], calls
            no_defaults(calls[1])
    print("PASS restart helper relaunch drops original and routed flags, including loop fallback")

    node = install / "node"
    personal = install / "personal"
    node.mkdir()
    personal.mkdir()
    shutil.copy2(repo / "template/node/node.sh", node / "node.sh")
    (node / "node.conf").write_text("PA_MODEL=opus\nNODE_MODEL=haiku\n")
    (home / ".claude.json").write_text(json.dumps({
        "projects": {str(personal): {"hasTrustDialogAccepted": True}}}))
    pa = repo / "template/node/pa-start.sh"
    calls = run(entry=pa, extra={"ROUTE_RESULT": "over|sonnet|low|fixture"})
    assert len(calls) == 1 and calls[0][calls[0].index("--model") + 1] == "opus"
    assert "--session-id" in calls[0] and "--effort" not in calls[0]
    recorded = (node / "pa.session").read_text().strip()
    calls = run(entry=pa, extra={"ROUTE_RESULT": "over|sonnet|low|fixture"})
    assert len(calls) == 1 and calls[0][calls[0].index("--resume") + 1] == recorded
    no_defaults(calls[0])
    assert (node / "pa.session").read_text().strip() == recorded
    print("PASS PA_MODEL applies to fresh PA sessions only")

    calls = run(entry=pa, extra={"MEGAVIBE_NODE_TEST_RESUME_SECS": "30"})
    assert len(calls) == 2, calls
    no_defaults(calls[0])
    assert "--session-id" in calls[1] and calls[1][calls[1].index("--model") + 1] == "opus"
    print("PASS failed PA resume applies PA_MODEL only to the fresh fallback")

    (node / "node.conf").write_text("PA_MODEL=\nNODE_MODEL=haiku\n")
    (node / "pa.session").unlink()
    calls = run(entry=pa, extra={"ROUTE_RESULT": "over|sonnet|low|fixture"})
    no_defaults(calls[0])
    assert "--session-id" in calls[0]
    print("PASS fresh PA without PA_MODEL retains its default")

    script(install / "scripts/claude-auth-check.sh", 'exit 0\n')
    calls = run(entry=repo / "template/node/node.sh")
    assert len(calls) == 1 and calls[0][calls[0].index("--model") + 1] == "haiku"
    assert "--resume" not in calls[0]
    print("PASS node recreation uses NODE_MODEL for a new session")

    records = node / "sessions"
    records.mkdir()
    record = records / "fixture"
    record.write_text(f"state=running\ndir={project}\ntask=task.md\nsid={env['SESSION']}\nmodel=opus\n")
    calls = run(["node", "session", "resume", "fixture"],
                extra={"ROUTE_RESULT": "over|sonnet|low|fixture"})
    assert len(calls) == 1 and calls[0][calls[0].index("--resume") + 1] == env["SESSION"]
    no_defaults(calls[0])
    calls = run(["node", "session", "resume", "fixture", "--fresh"])
    assert len(calls) == 1 and calls[0][calls[0].index("--model") + 1] == "opus"
    assert "--session-id" in calls[0] and "--resume" not in calls[0]
    print("PASS registered session resume preserves model; fresh uses saved launch model")
PY
