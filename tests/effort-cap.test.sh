#!/bin/bash
# /bin/bash tests/effort-cap.test.sh
# MEGAVIBE_EFFORT_CAP (scripts/effort-cap.sh) in each headless worker, against stub claude and codex CLIs that
# record their argv. The scripts run from a copy whose usage-route.sh prints a chosen sprint row.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
command -v jq >/dev/null 2>&1 || { echo "SKIP: needs jq"; exit 0; }
python3 - "$REPO" <<'PY'
import json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

repo = Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix="effort-cap-") as temporary:
    root = Path(temporary).resolve()
    home, project, binary, scripts = root / "home", root / "project", root / "bin", root / "home/.megavibe/scripts"
    for d in (home / ".codex", project / ".agent", binary, root / "tmp"):
        d.mkdir(parents=True)
    shutil.copytree(repo / "scripts", scripts)
    row, log, failing, codex = root / "row", root / "argv.jsonl", root / "failing", home / ".codex/config.toml"
    (scripts / "usage-route.sh").write_text(f'[ "$1" != sprint ] || cat "{row}"\n')
    stub = f'''#!{sys.executable}
import json, pathlib, sys
a = sys.argv[1:]
if a[:1] == ["auth"]: print('{{"loggedIn":true,"authMethod":"claude.ai"}}'); sys.exit()
if a[:2] == ["login", "status"]: print("Logged in using ChatGPT"); sys.exit()
if "--help" in a or "--version" in a: print("--ignore-rules --ignore-user-config"); sys.exit()
with open({str(log)!r}, "a") as f: f.write(json.dumps(a) + "\\n")
if "has-session" in a: sys.exit(1)
if not sys.stdin.isatty(): sys.stdin.read()
if pathlib.Path({str(failing)!r}).exists(): sys.exit(1)
for flag in ("-o", "--output-last-message"):
    if flag in a: pathlib.Path(a[a.index(flag) + 1]).write_text("F1 | P2 | a:1 | x | y\\n")
print('{{"type":"result","is_error":false,"result":"F1 | P2 | a:1 | x | y","total_cost_usd":0.0}}')
'''
    for name in ("claude", "codex", "tmux"):
        (binary / name).write_text(stub)
        (binary / name).chmod(0o755)
    (project / "a.txt").write_text("alpha\n")
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("MEGAVIBE_", "CLAUDE", "CODEX_", "ANTHROPIC_", "AMASS_", "GIT_"))}
    env.update(HOME=str(home), PATH=str(binary) + os.pathsep + env["PATH"], TMPDIR=str(root / "tmp"),
               MEGAVIBE_AMASS_GATE="0", AMASS_STAGGER="0", AMASS_CLAUDE=str(binary / "claude"), AMASS_CODEX=str(binary / "codex"))
    watch = ("import importlib.util, sys\ns = importlib.util.spec_from_file_location('watcher', sys.argv[1])\n"
             "m = importlib.util.module_from_spec(s); sys.modules['watcher'] = m; s.loader.exec_module(m); m._call_codex('x', 20)")
    tail = {"codex-review.sh": ["--strict", "--prompt", "p", "a.txt"], "claude-review.sh": ["--tools", "none", "--prompt", "p", "a.txt"],
            "second-opinion.sh": ["--problem", "p", "a.txt"], "codex-job.sh": ["--model", "m", "--prompt", "p", "--why", "w"],
            "amass.sh": ["--no-lens", "--whole", "1", "a.txt"]}

    def run(entry, *args, cap=None, sprint="", ok=True, **extra):
        log.write_text("")
        row.write_text(f"{sprint}|sprint|2.5|90|91|8|3.2|6h|ok|20\n")
        if entry == "watcher":
            command = [sys.executable, "-c", watch, str(scripts / "context-watcher.py")]
        else:
            if entry == "amass.sh":
                shutil.rmtree(root / "sweep", ignore_errors=True)
                args = ("run", "--out", str(root / "sweep"), *args)
            command = ["/bin/bash", str(scripts / entry), *args, *tail[entry]]
        r = subprocess.run(command, env=dict(env, **extra, **({} if cap is None else {"MEGAVIBE_EFFORT_CAP": cap})), cwd=project,
                           text=True, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        assert not ok or r.returncode == 0, (entry, args, r.stdout, r.stderr)
        # scratch and answer file names end in a random part
        text = re.sub(r"(/codex-ans\.|/tmp/[A-Za-z-]+\.)[A-Za-z0-9.]+", r"\1X", log.read_text())
        return [json.loads(l) for l in text.splitlines()], [l for l in r.stderr.splitlines() if l.startswith("effort cap:")]

    def effort(argv):
        found = [a.split("=", 1)[1].strip('"') for a in argv if a.startswith("model_reasoning_effort=")]
        found += [argv[i + 1] for i, a in enumerate(argv) if a == "--effort"]
        assert len(found) < 2, argv
        return found[0] if found else None

    def check(want, entry, *args, lines=None, **kw):
        calls, said = run(entry, *args, **kw)
        assert calls and {effort(c) for c in calls} == {want}, (entry, args, kw, calls)
        assert lines is None or len(said) == lines, (entry, args, kw, said)

    # 1. Unset or empty: the helper is not run and the requested or saved effort stays; a helper that is missing,
    #    empty or failing leaves the same argv when the cap is set.
    helper = scripts / "effort-cap.sh"
    source, ran = helper.read_text(), root / "ran"
    codex.write_text('model_reasoning_effort = "xhigh"\n')
    entries = ((None, "codex-review.sh"), ("xhigh", "codex-review.sh", "--effort", "xhigh"), (None, "claude-review.sh"),
               ("high", "claude-review.sh", "--as-reviewer"), ("max", "claude-review.sh", "--effort", "max"),
               ("high", "second-opinion.sh"), ("high", "codex-job.sh", "--effort", "high"), ("xhigh", "watcher"),
               ("xhigh", "amass.sh", "--provider", "codex", "--codex-effort", "xhigh"), (None, "amass.sh", "--provider", "claude"))
    for want, entry, *args in entries:
        helper.write_text(f'echo low; : > "{ran}"\n')
        plain = run(entry, *args, MEGAVIBE_CODEX_EFFORT="xhigh")
        assert {effort(c) for c in plain[0]} == {want} and not plain[1], (entry, args, plain)
        assert run(entry, *args, cap="", MEGAVIBE_CODEX_EFFORT="xhigh") == plain and not ran.exists(), entry
        for broken in ("", "if [\n", "echo low; exit 3\n", "echo debug; echo low\n", "echo high\n"):
            helper.write_text(broken)
            assert run(entry, *args, cap="low", MEGAVIBE_CODEX_EFFORT="xhigh") == plain, (entry, broken)
    helper.rename(root / "gone")
    check("xhigh", "codex-review.sh", "--effort", "xhigh", cap="low")
    check("xhigh", "watcher", cap="low", MEGAVIBE_CODEX_EFFORT="xhigh")
    helper.write_text(source)
    print("PASS unset: helper not run, argv unchanged; a missing, empty, failing or talkative helper changes nothing")

    # 2. Requested efforts.
    codex.write_text("")
    for entry, provider, other in (("codex-review.sh", "codex", "claude"), ("claude-review.sh", "claude", "codex")):
        for cap, asked, want in (("high", "xhigh", "high"), ("medium", "high", "medium"), ("low", "high", "low"),
                                 ("high", "high", "high"), ("high", "low", "low"), ("0", "xhigh", "xhigh")):
            check(want, entry, "--effort", asked, cap=cap, lines=int(want != asked))
        check("xhigh", entry, "--effort", "xhigh", cap="turbo", lines=1)      # not a level: said once, no cap
        check("xhigh", entry, "--effort", "xhigh", cap="medium", sprint=provider, lines=0)
        check("medium", entry, "--effort", "xhigh", cap="medium", sprint=other, lines=1)
        check(None, entry, cap="low", lines=0)                                # nothing asked, nothing saved
    check("medium", "claude-review.sh", "--as-reviewer", cap="medium")
    check("medium", "second-opinion.sh", cap="medium")
    check("low", "codex-job.sh", "--effort", "high", cap="low", lines=1)
    check("medium", "amass.sh", "--provider", "codex", "--codex-effort", "xhigh", "--copies", "2", cap="medium", lines=1)
    check("low", "amass.sh", "--provider", "codex", cap="low", lines=0)
    check(None, "amass.sh", "--provider", "claude", cap="low", lines=0)
    print("PASS requested efforts obey the cap; the provider's own sprint lifts it")

    # 3. Saved Codex defaults, with LF and CRLF line ends; the watcher's retry runs on that default.
    for text, cap, want in (('model_reasoning_effort = "xhigh"  # note\n', "high", "high"),
                            ("model_reasoning_effort = 'medium'\n", "high", None),
                            ('model = "m"\nmodel_reasoning_effort = "xhigh"\n[tools]\nmodel_reasoning_effort = "low"\n', "medium", "medium"),
                            ('[tools]\nmodel_reasoning_effort = "xhigh"\n', "medium", None)):
        for data in (text, text.replace("\n", "\r\n")):
            codex.write_bytes(data.encode())
            check(want, "codex-review.sh", cap=cap)
    failing.write_text("")
    for text, want in (('model_reasoning_effort = "xhigh"\n', ["high", "high"]), ("", ["high", None])):
        codex.write_text(text)
        calls, _ = run("watcher", cap="high", ok=False, MEGAVIBE_CODEX_EFFORT="xhigh")
        assert [effort(c) for c in calls] == want, calls
    print("PASS saved Codex defaults, CRLF and the watcher's retry")

    # 4. The watcher runs under a tmux server with its own environment: the start hook hands the cap over.
    (project / "t.jsonl").write_text("")
    for cap, prefix in ((None, "python3 "), ("high", "MEGAVIBE_EFFORT_CAP=high python3 ")):
        log.write_text("")
        subprocess.run(["/bin/bash", str(repo / "template/.claude/hooks/start-context-watcher.sh")], cwd=project, check=True, text=True,
                       input=json.dumps({"session_id": "fixture", "transcript_path": str(project / "t.jsonl")}),
                       env=dict(env, **({} if cap is None else {"MEGAVIBE_EFFORT_CAP": cap})))
        new = [c for c in map(json.loads, log.read_text().splitlines()) if c[0] == "new"]
        assert len(new) == 1 and new[0][-1].startswith(prefix), new
    print("PASS the watcher's start hook passes the cap on")
PY
grep -q '"$REPO_DIR/scripts/effort-cap.sh"' "$REPO/megavibe" && grep -q '"$SCRIPT_DIR/scripts/effort-cap.sh"' "$REPO/setup.sh"
echo "PASS both install lists carry the helper"
