#!/usr/bin/env python3
"""Synchronize settings, record generated project files and uninstall them."""
import argparse
from contextlib import contextmanager, nullcontext
import copy
from decimal import Decimal, InvalidOperation
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shlex
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata

INSTALL = Path(__file__).resolve().parents[1]
TEMPLATE = INSTALL / "template"
MANIFEST = ".claude/megavibe-files.json"
RUNNER = '"$HOME/.megavibe/scripts/guard-run.sh" '
UNCHECKED = object()


def read_json(path):
    with path.open() as stream:
        value = json.load(stream)
    if not isinstance(value, dict):
        raise ValueError(f"expected an object: {path}")
    return value


def read_bytes_or_missing(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


@contextmanager
def settings_lock(directory, *, protect=True):
    """Coordinate with init, uninstall and the launcher's settings writer."""
    if protect:
        protect_metadata(directory)
    lock = directory / ".settings.json.lock"
    deadline = time.monotonic() + 5
    # Keep one inode for every writer, including waiters. Unlinking a flock
    # file lets a newcomer lock a different inode while a waiter holds this one.
    # The kernel releases this lock on exit, including an interrupted writer.
    try:
        fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    except IsADirectoryError:
        # The older mkdir lock has no owner record. Its age cannot distinguish
        # an abandoned lock from a writer paused before publishing settings.
        raise ValueError(
            f"legacy settings lock directory: {lock}\n"
            "Wait for the older settings writer to finish. If all settings writers "
            "have stopped, remove the empty directory with:\n"
            f"rmdir {shlex.quote(str(lock))}\n"
            "Then retry the same command. Keep a nonempty directory for inspection."
        ) from None
    with os.fdopen(fd, "a") as stream:
        while True:
            try:
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise ValueError("settings are locked; retry after the other writer finishes")
                time.sleep(0.1)
        yield


def write_json(path, value, expected=UNCHECKED, *, protect=True):
    content = (json.dumps(value, indent=2) + "\n").encode("utf-8")
    return write_bytes(path, content, expected, protect=protect)


def write_bytes(path, content, expected=UNCHECKED, *, protect=True):
    # Protect staging before it can contain private settings or local paths.
    # The same rule covers interrupted writes and renamed settings targets.
    if protect:
        protect_metadata(path.parent)
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    fd, name = tempfile.mkstemp(prefix=".megavibe-tmp-" + path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(name, mode)
        # Check after staging, fsync and chmod, while the caller still holds
        # the shared settings lock. Editors that ignore the lock are detected
        # up to this publication boundary.
        if expected is not UNCHECKED and read_bytes_or_missing(path) != expected:
            raise ValueError("settings changed during update; retry after the other writer finishes")
        os.replace(name, path)
        return content
    finally:
        if os.path.exists(name):
            os.unlink(name)


def hook_commands(settings):
    hooks = settings.get("hooks", {})
    if not isinstance(hooks, dict):
        raise ValueError("hooks must be an object")
    for groups in hooks.values():
        if not isinstance(groups, list):
            raise ValueError("hook event must contain an array")
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
                raise ValueError("invalid hook group")
            for hook in group["hooks"]:
                if not isinstance(hook, dict):
                    raise ValueError("invalid hook registration")
                if hook.get("type") == "command" and isinstance(hook.get("command"), str):
                    yield hook["command"]


def generated_commands(project):
    paths = set(hook_commands(read_json(TEMPLATE / ".claude/settings.json")))
    paths.update(".claude/hooks/" + name for name in (
        "block-disk-growth.sh", "codex-approval-never.sh", "block-plan-mode.sh",
        "kube-token.sh"))
    # Generic retired names (session-start.sh, snapshot.sh) are ambiguous even
    # beside a complete bundle. Only explicit manifest entries own them.
    return command_forms(project, paths)


def command_forms(project, paths):
    commands = set()
    for relative in paths:
        if not relative.startswith(".claude/hooks/"):
            continue
        absolute = str(project / relative)
        # jq @sh always quotes strings; shlex.quote leaves plain paths bare.
        quoted = "'" + absolute.replace("'", "'\\''") + "'"
        forms = {relative, absolute, '"' + absolute + '"', quoted, shlex.quote(absolute)}
        commands.update(forms)
        commands.update(RUNNER + form for form in forms)
    return commands


def legacy_commands(settings, project):
    """Recognize a generated hook bundle, including a former project path."""
    roots = {}
    for event, groups in settings.get("hooks", {}).items():
        for group in groups:
            for hook in group["hooks"]:
                if hook.get("type") != "command" or not isinstance(hook.get("command"), str):
                    continue
                command = hook["command"]
                bare = command.removeprefix(RUNNER)
                try:
                    words = shlex.split(bare)
                except ValueError:
                    continue
                if len(words) != 1:
                    continue
                path = Path(words[0])
                if not path.is_absolute():
                    path = project / path
                if path.parent.name != "hooks" or path.parent.parent.name != ".claude":
                    continue
                root = path.parent.parent.parent
                if root not in roots:
                    roots[root] = (generated_commands(root), set())
                commands, signatures = roots[root]
                if command in commands:
                    signatures.add((event, group.get("matcher", ""), path.name))
    # An isolated reference to another project's hook is custom configuration.
    # Require the core bundle across three events before inferring ownership.
    required = {("PreToolUse", "Bash", "block-dangerous-bash.sh"),
                ("PostToolUse", ".*", "log-tool-event.sh"),
                ("SessionStart", "startup", "on-session-start.sh")}
    owned = set()
    for commands, signatures in roots.values():
        if required <= signatures:
            owned.update(commands)
    return owned


def regular_file(project, relative):
    parts = PurePosixPath(relative).parts
    if (not parts or parts[0] != ".claude" or ".." in parts
            or str(PurePosixPath(relative)) != relative):
        raise ValueError("invalid manifest path")
    path = project
    for part in parts:
        path = path / part
        if path.is_symlink():
            return None
    return path if path.is_file() else None


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read_manifest(project):
    path = project / MANIFEST
    if not path.exists():
        return {"version": 1, "files": {}, "commands": []}
    if path.is_symlink():
        raise ValueError("ownership manifest must not be a symlink")
    value = read_json(path)
    if (value.get("version") != 1 or not isinstance(value.get("files"), dict)
            or not isinstance(value.get("commands"), list)
            or not all(isinstance(c, str) for c in value["commands"])):
        raise ValueError("invalid ownership manifest")
    for relative, checksum in value["files"].items():
        regular_file(project, relative)
        if not isinstance(checksum, str) or len(checksum) != 64:
            raise ValueError("invalid manifest checksum")
    return value


def record(project):
    manifest = read_manifest(project)
    settings = read_json(project / ".claude/settings.json")
    owned = generated_commands(project)
    manifest["commands"] = sorted(set(hook_commands(settings)) & owned)
    for source in (TEMPLATE / ".claude").rglob("*"):
        relative = source.relative_to(TEMPLATE).as_posix()
        if relative == ".claude/settings.json" or not source.is_file():
            continue
        destination = regular_file(project, relative)
        if destination:
            checksum = digest(destination)
            if checksum == digest(source):
                manifest["files"][relative] = checksum
    # The parent can be shared with another worktree. Its own ignore file
    # protects the manifest in the owning checkout before any paths are saved.
    protect_metadata((project / MANIFEST).parent)
    write_json(project / MANIFEST, manifest)


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)


def unregister(settings, owned):
    list(hook_commands(settings))
    removed = 0
    for event, groups in list(settings.get("hooks", {}).items()):
        retained = []
        for group in groups:
            hooks = [h for h in group["hooks"]
                     if not (h.get("type") == "command" and h.get("command") in owned)]
            removed += len(group["hooks"]) - len(hooks)
            if hooks or not group["hooks"]:
                retained.append(dict(group, hooks=hooks))
        if retained:
            settings["hooks"][event] = retained
        else:
            del settings["hooks"][event]
    return removed


def protect_metadata(directory):
    path = directory / ".gitignore"
    if path.is_symlink():
        raise ValueError("linked ignore file; cannot protect local settings metadata")
    rules = ("/settings.json\n/settings.json.megavibe-backup*\n/settings.local.json.megavibe-backup*\n"
             "/settings.json.tmp\n/settings.json.tmp.*\n/settings.local.json.tmp\n/settings.local.json.tmp.*\n"
             "/.settings.json.*\n/.settings.local.json.*\n"
             "/megavibe-files.json\n/.settings.json.lock\n/.megavibe-tmp-*\n")
    existing = path.read_text() if path.exists() else ""
    if not existing.endswith(rules):
        with path.open("a") as stream:
            stream.write("\n" + rules)
            stream.flush()
            os.fsync(stream.fileno())


def backup_settings(path, before, *, protect=True):
    if protect:
        protect_metadata(path.parent)
    fd, backup = tempfile.mkstemp(prefix=path.name + ".megavibe-backup.", dir=path.parent)
    with os.fdopen(fd, "wb") as stream:
        stream.write(before)
        stream.flush()
        os.fsync(stream.fileno())
    return backup


def reject_json_constant(value):
    raise ValueError(f"invalid JSON constant: {value}")


def parse_settings_object(content):
    # jq accepts some non-JSON tokens. Check strict syntax and compare objects
    # without converting numbers to floats. jq can normalize exponent spelling.
    def number(token):
        try:
            return (Decimal(token),)
        except InvalidOperation as exc:
            raise ValueError("settings number is outside the decimal range") from exc

    settings = json.loads(content, parse_int=number, parse_float=number,
                          parse_constant=reject_json_constant)
    if not isinstance(settings, dict):
        raise ValueError("expected a settings object")
    return settings


def find_jq():
    """First jq that supports decimal literals; Apple's /usr/bin/jq does not."""
    seen = []
    override = os.environ.get("MEGAVIBE_JQ")
    dirs = os.environ.get("PATH", "").split(os.pathsep) + [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    for cand in ([override] if override else []) + [os.path.join(d, "jq") for d in dirs if d]:
        if (cand in seen or not os.path.isabs(cand)
                or not (os.path.isfile(cand) and os.access(cand, os.X_OK))):
            continue
        seen.append(cand)
        try:
            probe = subprocess.run([cand, "-n", "have_decnum"], stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if probe.returncode == 0 and probe.stdout.strip() == b"true":
            return cand
    raise ValueError("no jq with decimal number support found (tried: "
                     + (", ".join(seen) or "none") + "); brew install jq")


def merge_user_settings(original_path, defaults, jq_filter):
    """Apply a setup filter to one locked snapshot, following dotfile links."""
    path = original_path.resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    # Project ignore rules do not belong in a user or dotfiles directory.
    with settings_lock(path.parent, protect=False):
        if path.exists() and not path.is_file():
            raise ValueError("expected a regular settings file")
        before = read_bytes_or_missing(path)
        source = before if before is not None else b"{}"
        settings = parse_settings_object(source)
        validate = ('if length != 1 or (.[0] | type) != "object" then '
                    'error("expected one settings object") '
                    'elif have_decnum then .[0] '
                    'else error("jq must support decimal number literals") end')
        result = subprocess.run(
            [find_jq(), "-es", "--argjson", "mv", defaults, f"{validate} | ({jq_filter})"],
            input=source, stdout=subprocess.PIPE, check=True,
        )
        content = result.stdout
        merged = parse_settings_object(content)
        if before is not None and merged == settings:
            print("already present")
            return
        if original_path.resolve() != path:
            raise ValueError("settings link changed during update; retry")
        if before is None:
            write_bytes(path, content, expected=None, protect=False)
            print("created")
            return
        backup = backup_settings(original_path, before, protect=False)
        # SHORTCUT: overwrite in place to keep the inode, ACLs, xattrs and
        # ownership. An interrupted write can leave partial JSON. The private
        # backup is flushed before the overwrite and kept for recovery.
        with os.fdopen(os.open(path, os.O_RDWR | os.O_NOFOLLOW), "r+b") as stream:
            if (stream.read() != before or original_path.resolve() != path
                    or not os.path.samestat(os.fstat(stream.fileno()), path.lstat())):
                raise ValueError("settings changed during update; retry after the other writer finishes")
            try:
                stream.seek(0)
                stream.write(content)
                stream.truncate()
                stream.flush()
                os.fsync(stream.fileno())
            except OSError as exc:
                raise ValueError(f"{exc}; backup kept at {backup}") from exc
        print(f"updated (backup at {backup})")


# The non-switchable reviewer is an agent, not a hook. No shipped hook is
# documented as mandatory; keep this explicit for future protocol additions.
REQUIRED_HOOKS = frozenset()


def hooks_off(project, *, quiet=False):
    path = project / ".claude/megavibe-hooks.off"
    if not path.exists():
        return []
    shipped = {p.name for p in (TEMPLATE / ".claude/hooks").glob("*.sh") if p.is_file()}
    disabled = []
    seen = set()
    with path.open(newline=None) as stream:
        for number, line in enumerate(stream, 1):
            line = line.rstrip("\r\n")
            if any(unicodedata.category(char) in ("Cc", "Cf", "Zl", "Zp") for char in line):
                if not quiet:
                    print(f"megavibe: control character in {path} line {number}; ignored", file=sys.stderr)
                continue
            name = line.split("#", 1)[0].strip()
            if not name or name in seen:
                continue
            seen.add(name)
            if name in REQUIRED_HOOKS:
                if not quiet:
                    print(f"megavibe: hook {name} cannot be switched off (required by the protocol)", file=sys.stderr)
            elif name not in shipped:
                if not quiet:
                    print(f"megavibe: unknown hook {name} in megavibe-hooks.off; ignored", file=sys.stderr)
            else:
                disabled.append(name)
    return disabled


def filter_hooks(project, settings, disabled):
    if not disabled:
        return settings
    settings = copy.deepcopy(settings)
    # Match the generated command forms, including the guard runner, rather
    # than substrings: quoted prose and another project's hooks are custom.
    commands = command_forms(project, (".claude/hooks/" + name for name in disabled))
    unregister(settings, commands)
    return settings


def validate_optout_target(project, disabled):
    """Reject external settings before any initialization or transaction writes."""
    original = project / ".claude/settings.json"
    target = original.resolve()
    if not disabled or project in target.parents:
        return target
    # The dedicated worktree command shares .claude with its own main checkout.
    # Use Git's registered checkout paths, never infer ownership from a symlink.
    if (project / ".claude").is_symlink():
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        result = subprocess.run(["git", "-C", str(project), "worktree", "list", "--porcelain", "-z"],
                                env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        roots = [Path(os.fsdecode(field[len(b"worktree "):])).resolve()
                 for field in result.stdout.split(b"\0") if field.startswith(b"worktree ")]
        if result.returncode == 0 and roots and project in roots[1:]:
            main = roots[0]
            shared = (main / ".claude").resolve()
            if (main in shared.parents and (project / ".claude").resolve() == shared
                    and main in target.parents):
                return target
    raise ValueError(f"refusing hook opt-out: {original} resolves outside the project root ({target})")


def sync_settings(project, template):
    """Replace owned commands using one locked settings snapshot."""
    list(hook_commands(template))
    disabled = hooks_off(project)
    path = validate_optout_target(project, disabled)
    template = filter_hooks(project, template, disabled)
    original_path = project / ".claude/settings.json"
    # Preserve an intentional settings symlink and coordinate at its validated target.
    with settings_lock(path.parent):
        before = read_bytes_or_missing(path)
        settings = json.loads(before) if before is not None else {}
        if not isinstance(settings, dict):
            raise ValueError("expected a settings object")
        list(hook_commands(settings))
        previous = copy.deepcopy(settings)
        manifest = read_manifest(project)
        owned = generated_commands(project) | set(manifest["commands"]) | legacy_commands(settings, project)
        settings = filter_hooks(project, settings, disabled)
        unregister(settings, owned)
        if settings.get("plansDirectory") is None:
            settings["plansDirectory"] = template.get("plansDirectory")
        hooks = settings.setdefault("hooks", {})
        for event, groups in template["hooks"].items():
            hooks[event] = hooks.get(event, []) + groups
        if not (project / MANIFEST).exists():
            # Save recognized commands before publishing settings so an
            # interrupted migration can retry with the same ownership record.
            manifest["commands"] = sorted((set(hook_commands(previous)) & owned)
                                          | set(hook_commands(template)))
            write_json(project / MANIFEST, manifest)
        if before is not None and settings == previous:
            return
        if before is not None:
            # Back up the exact input to the merge, never a later edit.
            backup_settings(original_path, before)
        if original_path.resolve() != path:
            raise ValueError("settings link changed during update; retry")
        write_json(path, settings, expected=before)


def set_env(path, key, value):
    """Edit one launcher setting using the same lock as project initialization."""
    path = path.resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    with settings_lock(path.parent):
        before = read_bytes_or_missing(path)
        settings = json.loads(before) if before is not None else {}
        if not isinstance(settings, dict):
            raise ValueError("expected a settings object")
        env = settings.get("env") or {}
        if not isinstance(env, dict):
            raise ValueError("expected an env object")
        if value:
            env[key] = value
        else:
            env.pop(key, None)
        if env:
            settings["env"] = env
        else:
            settings.pop("env", None)
        write_json(path, settings, expected=before)


def uninstall(project, apply):
    paths = [project / ".claude" / name for name in ("settings.json", "settings.local.json")]
    if (project / ".claude").is_symlink() or any(p.is_symlink() for p in paths):
        raise ValueError("shared or linked settings: uninstall from the owning project")
    manifest = read_manifest(project)
    owned = generated_commands(project) | set(manifest["commands"])
    changes = []
    expected = {}
    remaining_text = []
    removed = 0
    keep_generated = False
    # Inspect both project scopes before writing either or selecting any file.
    for path in paths:
        before = read_bytes_or_missing(path)
        expected[path] = before
        if before is None:
            continue
        settings = json.loads(before)
        list(hook_commands(settings))
        count = unregister(settings, owned | legacy_commands(settings, project))
        keep_generated = keep_generated or bool(settings.get("hooks"))
        removed += count
        remaining_text.extend(strings(settings))
        changes.append((path, before, settings, count))

    selected = []
    for relative, checksum in manifest["files"].items():
        path = regular_file(project, relative)
        if path is None:
            continue
        if digest(path) != checksum or any(path.name in text for text in remaining_text):
            print(f"Keeping modified or referenced file: {relative}")
            continue
        selected.append(path)
    # Custom configuration can depend indirectly on generated hooks, rules,
    # skills or agents. Retain all supporting files when such configuration stays.
    for name in ("CLAUDE.md", "CLAUDE.local.md", ".claude/CLAUDE.md"):
        instructions = project / name
        if instructions.is_symlink() or (read_bytes_or_missing(instructions) or b"").strip():
            keep_generated = True
    selected_set = set(selected)
    for folder in ("hooks", "rules", "skills", "agents", "commands"):
        directory = project / ".claude" / folder
        if directory.is_symlink():
            keep_generated = True
        if any(p not in selected_set and (p.is_file() or p.is_symlink())
               for p in directory.rglob("*")):
            keep_generated = True
    if keep_generated:
        selected = []
        print("Keeping generated files for retained custom configuration and its dependencies.")
    if not (project / MANIFEST).exists():
        print("No ownership manifest; generated files will be retained.")
    print(f"Owned registrations: {removed}; unchanged generated files for Trash: {len(selected)}")
    if not apply:
        print("Preview only. Use --apply to unregister hooks and move these files to Trash.")
        for path in selected:
            print(path.relative_to(project))
        return
    trash = INSTALL / "scripts/trash.sh"
    if selected and not trash.is_file():
        raise ValueError("trash.sh is unavailable; nothing changed")
    for settings_path, before, settings, count in changes:
        if not count:
            continue
        backup = backup_settings(settings_path, before)
        expected[settings_path] = write_json(settings_path, settings, expected=before)
        print(f"Settings backup: {backup}")
    # File selection depends on both scopes, even one that was empty or absent.
    # Compare against our own published bytes, never a later editor's contents.
    for path, content in expected.items():
        if path.is_symlink() or read_bytes_or_missing(path) != content:
            raise ValueError("settings changed during uninstall; generated files retained; "
                             "retry after the other writer finishes")
    # Registration removal must finish before the first file leaves the project.
    for path in selected:
        relative = path.relative_to(project).as_posix()
        current = regular_file(project, relative)
        if current is None or digest(current) != manifest["files"][relative]:
            raise ValueError("generated file changed during uninstall; remaining files retained")
        subprocess.run(["bash", str(trash), "--", str(path)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("record", "uninstall", "sync-settings", "set-env",
                                          "protect-metadata", "merge-user-settings",
                                          "filter-hooks", "hook-status", "validate-optout"))
    parser.add_argument("project", type=Path)
    parser.add_argument("--quiet", action="store_true")
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--key")
    parser.add_argument("--value", default="")
    parser.add_argument("--jq-filter")
    args = parser.parse_args()
    try:
        if args.action == "merge-user-settings":
            if not args.jq_filter:
                parser.error("merge-user-settings requires --jq-filter")
            merge_user_settings(args.project, args.value, args.jq_filter)
            return
        if args.action == "set-env":
            if not args.key:
                parser.error("set-env requires --key")
            set_env(args.project, args.key, args.value)
            return
        project = args.project.resolve(strict=True)
        if project == Path.home().resolve() and args.action != "hook-status":
            parser.error("the home directory is not a project")
        if args.action == "validate-optout":
            validate_optout_target(project, hooks_off(project, quiet=True))
        elif args.action in ("filter-hooks", "hook-status"):
            disabled = hooks_off(project, quiet=args.quiet)
            if args.action == "filter-hooks":
                json.dump(filter_hooks(project, json.load(sys.stdin), disabled), sys.stdout)
            elif disabled:
                print("megavibe: project hooks switched off: " + ", ".join(disabled))
            else:
                print("megavibe: project hooks switched off: none")
        elif args.action == "record":
            record(project)
        elif args.action == "protect-metadata":
            protect_metadata(project / ".claude")
        elif args.action == "sync-settings":
            sync_settings(project, json.load(sys.stdin))
        else:
            with settings_lock((project / ".claude").resolve()) if args.apply else nullcontext():
                uninstall(project, args.apply)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"project-files: {exc}\n")


if __name__ == "__main__":
    main()
