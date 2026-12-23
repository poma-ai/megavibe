"""Local script floor integration cases; never execute fixture commands."""
import json
import ast
import os
from pathlib import Path
import subprocess
import sys
import time
import shutil
import re

hook, root, fixtures = map(Path, sys.argv[1:4])
cases = json.loads(fixtures.read_text())
passed = failed = 0


def check(name, command, tool=None, limit=None, env=None):
    global passed, failed
    start = time.monotonic()
    try:
        result = subprocess.run(
            ["/bin/bash", str(hook)], input=json.dumps({"tool_name": "Bash",
             "cwd": str(root), "tool_input": {"command": command}}),
            text=True, capture_output=True, timeout=limit or 10, env=env)
        elapsed = time.monotonic() - start
        output = json.loads(result.stdout) if result.stdout.strip() else {}
        detail = output.get("hookSpecificOutput", {})
        reason = detail.get("permissionDecisionReason", "").split("\n")[0]
        expected = (f"Runs a local script that sends a delete through {tool}; "
                    "the destination may have no Trash.")
        valid = result.returncode == 0 and (
            detail.get("permissionDecision") == "ask" and reason == expected
            if tool else not result.stdout.strip())
        if limit:
            valid &= elapsed < limit
        if not valid:
            raise AssertionError(f"rc={result.returncode}, {reason or result.stdout!r}")
        passed += 1
        if limit:
            print(f"floor {name}: {elapsed:.3f}s (< {limit}s)", flush=True)
    except (AssertionError, subprocess.TimeoutExpired, ValueError) as exc:
        failed += 1
        print(f"FAIL: floor {name}: {exc}", flush=True)


for name, body, tool in cases:
    filename = name if name in {"session-ctl", "session-list", "status-report"} else "floor-" + name
    for base in (root, root / "sub"):
        path = base / "tools" / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"#!/bin/bash\n" + body.encode("utf-8", errors="surrogateescape") + b"\n")
        path.chmod(0o755)
    for command in (f"./tools/{filename}", f"cd sub && ./tools/{filename}",
                    f"bash tools/{filename}", f"source tools/{filename}"):
        check(name + " " + command, command, tool)

for name in ("session-ctl", "session-list", "status-report"):
    for prefix in ("", "cd sub && "):
        for args in (" list", " list --all", ""):
            check(name + args, prefix + "tools/" + name + args)

tree = root / "tree"
(tree / "tests").mkdir(parents=True)
for name, body, tool in cases:
    if name.startswith("noise-"):
        (tree / "tests" / (name + ".sh")).write_text(body)
(tree / "build.sh").write_text("#!/bin/bash\necho build\n")
(tree / "build.sh").chmod(0o755)
for command in ('for f in tests/*.sh; do bash "$f"; done',
                'cd "$DIR" && ./build.sh', '(cd "$REPO" && ./build.sh)',
                "find tests -name '*.sh' -exec bash {} \\;"):
    old_root = root
    root = tree
    check("tree " + command, command)
    root = old_root

heavy = root / "heavy.sh"
heavy.write_text("#!/bin/bash\necho " + "'x'\"y\" " * 15000 + "\n")
heavy.chmod(0o755)
check("100 KB quote pairs", "./heavy.sh", limit=2)
# Exercise the Python twin with the same input and no Perl on PATH.
noperl = root / "noperl"
noperl.mkdir()
for directory in (Path("/bin"), Path("/usr/bin")):
    for path in directory.iterdir():
        target = noperl / path.name
        if not path.name.startswith("perl") and not target.exists():
            target.symlink_to(path)
for name in ("python3", "jq", "rmtrash"):
    source = sys.executable if name == "python3" else shutil.which(name)
    if source:
        target = noperl / name
        target.unlink(missing_ok=True)
        target.symlink_to(source)
no_perl_env = dict(os.environ, PATH=str(noperl))
check("100 KB quote pairs without Perl", "./heavy.sh", env=no_perl_env)
# Time the Python prefilter itself, separately from loading the full typed parser.
source = hook.read_text().split("exec 3<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
names = {"script_logical_lines", "script_transport_hit", "files_hit", "runnable",
         "TRANSPORT_NAMES", "PSSH_LIKE", "RUN_SUFFIX", "RUN_BEFORE",
         "new_positions", "NEW_ONLY", "CLIENT", "BETWEEN", "PREFIX", "RUNS"}
nodes = [node for node in ast.parse(source).body
         if (isinstance(node, ast.FunctionDef) and node.name in names)
         or (isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id in names for t in node.targets))]
namespace = dict(os=os, re=re, HOME_DIR=os.environ["HOME"])
exec(compile(ast.Module(body=nodes, type_ignores=[]), "<prefilter>", "exec"), namespace)
start = time.monotonic()
hit = namespace["files_hit"]("./heavy.sh", str(root))
elapsed = time.monotonic() - start
if not hit and elapsed < 2:
    passed += 1
    print(f"floor Python prefilter, 100 KB quote pairs: {elapsed:.3f}s (< 2s)", flush=True)
else:
    failed += 1
    print(f"FAIL: floor Python prefilter: hit={hit}, elapsed={elapsed:.3f}s", flush=True)
for command, tool in (("tools/session-ctl list --all", None), ("tools/status-report", None),
                      ("./tools/floor-literal", "ssh"), ("./tools/floor-prose", "ssh"),
                      ("./tools/floor-router", "ssh"), ("./tools/floor-noise-comment", None),
                      ("./tools/floor-noise-url", None), ("./tools/floor-noise-term", None)):
    check("without Perl " + command, command, tool, env=no_perl_env)
# Every fixture must keep its decision without Python, with and without Perl.
for name in list(noperl.iterdir()):
    if name.name.startswith("python"):
        name.unlink()
for with_perl in (False, True):
    if with_perl:
        (noperl / "perl").symlink_to(shutil.which("perl"))
    for command in ("cat ./tools/floor-literal", "echo ./tools/floor-literal"):
        check("script path as data " + command, command, env=no_perl_env)
    for name, body, tool in cases:
        filename = name if name in {"session-ctl", "session-list", "status-report"} else "floor-" + name
        for command in (f"./tools/{filename}", f"cd sub && ./tools/{filename}",
                        f"bash tools/{filename}", f"source tools/{filename}"):
            check(f"without Python (Perl={with_perl}) " + command, command, tool, env=no_perl_env)
for body in (b"#!/bin/bash\r\nssh host.example uptime\r\n",
             b"#!/bin/bash\n# \xff\xfe\nssh host.example uptime\n"):
    heavy.write_bytes(body)
    check("odd bytes / CRLF", "./heavy.sh")

print(f"remote-delete floor cases: {passed} passed, {failed} failed", flush=True)
sys.exit(bool(failed))
