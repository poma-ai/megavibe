"""False asks of the remote-delete guard and the deletes next to them; never execute fixture commands.

remote-delete-quiet.py HOOK WORKDIR FIXTURES
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys

hook, root, fixtures = map(Path, sys.argv[1:4])
cases = json.loads(fixtures.read_text())
NO_ASK = object()


def reason(command):
    result = subprocess.run(["/bin/bash", str(hook)], text=True, capture_output=True, input=json.dumps(
        {"tool_name": "Bash", "cwd": str(root), "tool_input": {"command": command}}))
    if result.returncode:
        return f"blocked (rc={result.returncode})"
    if not result.stdout.strip():
        return None
    output = json.loads(result.stdout)["hookSpecificOutput"]
    return output["permissionDecisionReason"].split("\nCommand: ")[0] if output["permissionDecision"] == "ask" else "not an ask"


def check(case):
    name, command, expected = case
    got = reason(command)
    if expected is NO_ASK:      # a guard may refuse to run a file of its own; it must not ask
        expected, got = None, None if got and got.startswith("blocked") else got
    if expected == "stops" and got:      # with rmtrash the local guard refuses some spellings before anyone is asked
        return True
    if (got is None) if expected is None else (got is not None and expected in got):
        return True
    print(f"FAIL: quiet {name}: expected {expected or 'silence'}, got {got or 'silence'!r}", flush=True)
    return False


work = [(command, command, expected) for command, expected in cases["typed"]]
# Every line of this list holds a delete and was asked about before the guard learned to drop what it cannot read:
# it must still ask (or be refused), whatever the reason says.
work += [("kept " + command, command, "stops") for command in cases["kept"]]
# A client in a variable or behind a helper is judged at least as strictly as the same line with the client written out.
work += [("twin " + command, command, "stops") for pair in cases["twins"] for command in pair]
(root / "quiet" / "deploy files").mkdir(parents=True, exist_ok=True)
(root / "quiet" / "deploy files" / "payload.sh").write_text("rm -rf /srv/old\n")
(root / "quiet" / "big.txt").write_text("plain line of text\n" * 20000)
(root / "quiet" / "daemon.log").write_text('Jan 01 12:00:00 node dockerd[1]: level=info msg="ignoring event" module=libcontainerd\n' * 2000)
for name, body, tool in cases["scripts"]:
    (root / "quiet" / (name + ".sh")).write_text("#!/bin/bash\n" + body + "\n")
    work.append(("script " + name, f"bash quiet/{name}.sh", tool and f"Runs a local script that sends a delete through {tool};"))
# The files of this directory are fixtures full of transports and deletes; running one, or a script of this
# repository, must not ask.
here = Path(__file__).resolve().parent
for path in sorted([*here.glob("*.sh"), *(here.parent / "scripts").glob("*.sh")]):
    work.append((f"own {path.name}", f"bash {path}", NO_ASK))
with ThreadPoolExecutor(4) as pool:
    results = list(pool.map(check, work))
print(f"remote-delete quiet cases: {sum(results)} passed, {len(results) - sum(results)} failed", flush=True)
sys.exit(not all(results))
