#!/usr/bin/env python3
"""Is a person attending this Claude Code session right now?

  attendance.py < HOOK_INPUT_JSON

Exit 0: attended. Exit 1: not attended (one line on stdout says why). Exit 2: unknown.

Used before a command that asks the user for approval (the Trash greenlight script): a
permission prompt nobody can answer parks the whole session until someone returns, and
Claude Code has no timeout for it. Attended means the prompt that started the current
turn was typed by the person (a transcript entry with origin.kind "human") at most
MEGAVIBE_ATTENDED_MINUTES (20) ago. A turn started by a scheduled tick, a loop prompt, a
peer-session message or a task notification is not attended, however recently the person
last wrote; hook feedback does not start a turn. A subagent is never attended: its
questions do not reach the person. CLAUDE_CODE_SESSION_ATTENDED=0 marks the session
unattended; its value 1 is set by Claude Code for every interactive session and is not
read as attendance.

This is a fail-fast net, not consent: the permission prompt is the consent. An agent that
writes to the transcript only brings back the prompt it would have got before this check
existed.
"""
import datetime, json, os, re, sys

TAIL = 8 * 1024 * 1024


def minutes():
    v = os.environ.get("MEGAVIBE_ATTENDED_MINUTES", "")
    return int(v) if v.isdigit() and int(v) > 0 else 20


def last_human(path):
    """Epoch seconds of the prompt that started the current turn, when the person typed it;
    None when the current turn was started by anything else (a scheduled tick, a loop, a
    peer session, a task notification) or no such prompt is in the transcript tail.
    A turn-starting prompt is a user entry with text content that carries an origin or a
    prompt source; tool results, hook feedback and compaction summaries carry neither."""
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        f.seek(max(0, size - TAIL))
        lines = f.read().split(b"\n")
    for line in reversed(lines):
        if b'"user"' not in line:
            continue
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if not isinstance(r, dict) or r.get("type") != "user":
            continue
        msg = r.get("message")
        content = msg.get("content") if isinstance(msg, dict) else None
        if isinstance(content, list):      # text with images: a prompt; tool results are not
            if not content or any(not isinstance(c, dict) or c.get("type") == "tool_result" for c in content):
                continue
        elif not isinstance(content, str):
            continue
        if "origin" not in r and "promptSource" not in r:
            continue
        o = r.get("origin")
        if not isinstance(o, dict) or o.get("kind") != "human":
            return None                    # this turn was not started by a person
        ts = r.get("timestamp")
        if not isinstance(ts, str):
            continue
        try:
            t = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
        except ValueError:
            return None
        if t.tzinfo is None or t.timestamp() > now() + 300:
            return None                    # no zone, or from the future: not evidence of anyone
        return t.timestamp()
    if size > TAIL:
        # The window began inside the file: the turn's starting record may be one we cut
        # (a prompt with large images can exceed the tail). Not knowing is not "absent".
        raise LookupError("the current turn's start is not within the transcript tail")
    return None


def now():
    return datetime.datetime.now(datetime.timezone.utc).timestamp()


def main():
    # Claude Code sets this to 1 for every interactive session, for the whole session, so
    # it says nothing about the current turn: only an explicit 0 is a signal.
    if os.environ.get("CLAUDE_CODE_SESSION_ATTENDED", "") == "0":
        print("the session is marked unattended (CLAUDE_CODE_SESSION_ATTENDED=0)")
        return 1
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return 2
    if not isinstance(data, dict):
        return 2
    if data.get("scheduled") is True or data.get("is_interactive") is False:
        print("the hook input marks this turn as scheduled or non-interactive")
        return 1
    if data.get("agent_id") or re.search(r"/subagents/agent-[^/]+\.jsonl$", str(data.get("transcript_path", ""))):
        print("this is a subagent, whose questions do not reach the user")
        return 1
    path = data.get("transcript_path")
    if not isinstance(path, str) or not path:
        return 2
    try:
        t = last_human(path)
    except (OSError, LookupError):
        return 2
    limit = minutes()
    if t is None:
        print("no message typed by the user in this session's recent transcript")
        return 1
    age = max(0, now() - t) / 60
    if age > limit:
        print("the user's last typed message was %d minutes ago (attended means within %d)" % (age, limit))
        return 1
    return 0


if __name__ == "__main__":
    try:
        rc = main()
    except Exception:                      # a crash is "unknown" (exit 2), never "not attended"
        rc = 2
    sys.exit(rc)
