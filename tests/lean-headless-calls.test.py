#!/usr/bin/env python3
"""python3 tests/lean-headless-calls.test.py

Every headless `claude -p` call that megavibe ships must be lean: without these flags a one-shot call loads
the user's and the project's settings, rules, hooks and MCP servers, which costs many times the call itself.
A call that needs the conversation or the project is listed in EXEMPT with its reason; a new call is either
lean or added there on purpose. The test checks that each flag is present, not its value (the review worker
names its own tools), and reads the common spellings of a call, not every possible one."""
import ast, re, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LEAN = {"--no-session-persistence", "--disable-slash-commands", "--strict-mcp-config", "--setting-sources", "--tools"}
PRINT = {"-p", "--print"}
# With a print flag, one of these marks an argument list as a Claude call whatever its program is called
CLAUDE_OPTION = LEAN | {"--model", "--output-format", "--resume", "--system-prompt", "--dangerously-skip-permissions"}
# (file, text of the one call it covers): why it is not lean
EXEMPT = {
    ("megavibe", 'claude -p --resume "$1" --model "$2" "/compact '): "compacts the resumed conversation itself",
    ("template/node/pa-start.sh", 'claude -p --dangerously-skip-permissions "echo ok"'):
        "accepts the workspace trust of its folder, once",
}
QUOTED = r""""(?:\\.|[^"\\])*"|'[^']*'"""
# A shell word that names the CLI: claude, "$CLAUDE_BIN", ${CLAUDE_BIN}, /path/to/claude, the launcher's launch_claude
CLI = re.compile(r"""(?:^|[\s"'(/])(?:(?:launch_)?claude|\$\{?CLAUDE_BIN(?::-claude)?\}?)["']?(?=\s)""")
# A list of words in a Python program that a shell file embeds
LIST = re.compile(r"\[((?:" + QUOTED + r"|[^\]\"'\[])*)\]")
ARRAY = re.compile(r"\b\w+\+?=\(((?:" + QUOTED + r"|[^)\"'])*)\)")


def logical(text):
    """Shell source with comments dropped, continuation lines joined and each array on one line."""
    lines = [re.sub(r"^\s*#.*|(" + QUOTED + r")|\s#.*$", lambda m: m[1] or "", x) for x in text.split("\n")]
    text = re.sub(r"\\\n\s*", " ", "\n".join(lines))
    return ARRAY.sub(lambda m: m[0].replace("\n", " "), text)


def flags(words):
    return {w.strip("\"'()").split("=", 1)[0] for w in words}


def shell_calls(text):
    for line in logical(text).split("\n"):
        # `claude ... -p ...` up to the next command, or an array that holds the arguments of such a call
        commands = [re.match(r"(?:" + QUOTED + r"|[^;|&\"'])*", line[m.start():])[0] for m in CLI.finditer(line)]
        arrays = [m[1] for m in ARRAY.finditer(line)]
        for part in commands + arrays:
            words = re.findall(r"(?:" + QUOTED + r"|[^\s\"'])+", part)
            have = flags(words)
            if PRINT & have and (part in commands or CLAUDE_OPTION & have or flags(words[:1]) & PRINT):
                yield " ".join(part.split()), have


def embedded_calls(text):
    for m in LIST.finditer(text):
        have = flags(re.findall(QUOTED, m[1]))
        if PRINT & have and CLAUDE_OPTION & have:
            yield " ".join(m[1].split()), have


def names_claude(node):
    if isinstance(node, ast.Call) and node.args:  # shutil.which("claude")
        node = node.args[0]
    if isinstance(node, ast.Constant):
        return isinstance(node.value, str) and Path(node.value).name == "claude"
    return isinstance(node, ast.Name) and "claude" in node.id.lower()


def python_calls(text):
    for node in ast.walk(ast.parse(text)):
        if isinstance(node, (ast.List, ast.Tuple)):
            words = [e.value for e in node.elts if isinstance(e, ast.Constant) and isinstance(e.value, str)]
            if PRINT & flags(words) and (CLAUDE_OPTION & flags(words) or any(map(names_claude, node.elts))):
                yield " ".join(words), flags(words)


def calls(name, text):
    return list(python_calls(text)) if name.endswith(".py") else [*shell_calls(text), *embedded_calls(text)]


def shipped():
    files = [ROOT / "megavibe", *ROOT.glob("*.sh")]
    for top in ("scripts", "template"):
        files += [f for f in (ROOT / top).rglob("*") if f.suffix in (".sh", ".py")]
    return sorted(str(f.relative_to(ROOT)) for f in files if f.is_file())


class Lean(unittest.TestCase):
    def test_every_headless_call_is_lean_or_exempt(self):
        lean, used = [], []
        for name in shipped():
            for call, have in calls(name, (ROOT / name).read_text(encoding="utf-8", errors="replace")):
                key = [k for k in EXEMPT if k[0] == name and k[1] in call]
                used += key
                if not key:
                    self.assertEqual(LEAN - have, set(), f"{name}: not a lean call: {call[:160]}")
                    lean.append(name)
        self.assertEqual(sorted(used), sorted(EXEMPT), "each exemption covers exactly one call")
        for name in ("megavibe", "scripts/amass.sh", "scripts/claude-review.sh", "scripts/trash-review.py"):
            self.assertIn(name, lean, "the scan no longer finds a known call")

    def test_the_scan_sees_each_form(self):
        for name, text in (("a.sh", '  claude -p --model haiku "x"'), ("a.sh", '"$CLAUDE_BIN" -p --model "$1"'),
                           ("a.sh", "claude \\\n  -p x"), ("a.sh", "claude --model haiku -p x"), ("a.sh", "x | claude --print"),
                           ("a.sh", "ARGS=(\n  -p\n  --model x)"), ("a.sh", 'out=$(claude -p "a; b")'),
                           ("a.sh", "o=$(cat p | claude -p)"), ("a.sh", "( cd x && claude --print)"),
                           ("a.sh", '"${CLAUDE_BIN:-claude}" -p x'), ("a.sh", "ARGS=(-p --output-format json)"), ("a.sh", "x=$(launch_claude -p y)"),
                           ("a.sh", "python3 - <<'P'\nrun([\"claude\", \"-p\",\n  \"--model\", \"x\"])\nP"),
                           ("a.sh", 'ARGS=(--output-format json "-p" x)'), ("a.py", "run([cli, '-p', '--model', 'x'])"),
                           ("a.py", "run([shutil.which('claude'), '-p', 'x'])"), ("a.py", "run([CLAUDE_BIN, '-p'])"),
                           ("a.py", "run(['env', '-u', 'K', 'claude', '-p'])"),
                           ("a.py", "run(['claude',\n '-p', 'x'])"), ("a.py", "run(('/opt/bin/claude', '--print'))")):
            found = calls(name, text)
            self.assertEqual(len(found), 1, text)
            self.assertEqual(LEAN - found[0][1], LEAN, text)
        for name, text in (("a.sh", "# claude -p is lean"), ("a.sh", 'mkdir -p -- "$dir"'), ("a.sh", "OPTS=(-o x -p 22)"), ("a.sh", "claude auth status; ps -p 1"),
                           ("a.py", "'''claude -p'''\nrun(['ps', '-p', '1'])")):
            self.assertEqual(calls(name, text), [], text)

    def test_a_flag_before_a_closing_bracket_counts(self):
        self.assertIn("--tools", calls("a.sh", "o=$(claude -p x --tools)")[0][1])

    def test_a_flag_in_a_comment_or_a_later_command_does_not_count(self):
        for text in ('claude -p x # --tools ""', 'claude -p x; other --tools ""', 'claude -p "use --tools here"'):
            self.assertNotIn("--tools", calls("a.sh", text)[0][1], text)


if __name__ == "__main__":
    unittest.main()
