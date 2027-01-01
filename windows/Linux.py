"""Installs the Linux part. The Windows program runs this as the default
Linux user. It writes only to its own folder and asks the own command of each
agent in AGENTS to register the tools. Any other agent takes them by hand. It
never looks into a project."""

import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

NAME = "testvm"
MARK = "installed.json"
REQUIRED = {"cvm", "src/client.py", "src/names.py"}
AGENTS = {"codex": "Codex", "claude": "Claude Code"}


class Refused(Exception):
    pass


def place():
    return Path.home() / ".local/share/windows-to-vm-agent-adapter"


def programs():
    # Agents are often only on the PATH of the user's own shell.
    found = {}
    script = "".join(f'printf "\\n{name}=%s\\n" "$(type -P {name})";' for name in AGENTS)
    try:
        text = subprocess.run(["bash", "-lic", script], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=30, text=True, cwd=Path.home()).stdout
    except subprocess.TimeoutExpired:
        text = ""
    for line in text.splitlines():
        name, _, path = line.partition("=")
        if name in AGENTS and path.startswith("/") and not path.startswith("/mnt/") and os.access(path, os.X_OK):
            found[name] = path
    for name in AGENTS:
        if name not in found and shutil.which(name):
            found[name] = shutil.which(name)
    return found


def agent(path, *args):
    folder = str(Path(path).parent)
    return subprocess.run([path, "mcp", *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          timeout=60, text=True, cwd=Path.home(), env={**os.environ, "PATH": folder + ":" + os.environ.get("PATH", "")})


def registered(name, path, command):
    """yes, other or no. "other" is an entry that this program did not make."""
    shown = agent(path, "get", NAME)
    if shown.returncode != 0:
        return "no"
    text = shown.stdout
    if str(command) in text and "tools" in text:
        return "yes"
    return "other"


def register(name, path, command):
    state = registered(name, path, command)
    if state == "other":
        raise Refused(f"{AGENTS[name]} already has other tools named {NAME}. In your Linux, run: {name} mcp remove {NAME}")
    if state == "no":
        scope = ["--scope", "user"] if name == "claude" else []
        agent(path, "add", *scope, NAME, "--", str(command), "tools")
        if registered(name, path, command) != "yes":
            raise Refused(f"{AGENTS[name]} did not accept the tools. Start {AGENTS[name]} once in Linux, then try again.")


def install(files, version):
    if not REQUIRED.issubset(files):
        raise Refused("This file lacks a required Linux part. Download the setup again.")
    target = place()
    if os.path.lexists(target) and not (target / MARK).is_file():
        raise Refused(f"The folder {target} holds other files. Move it to another place, then try again.")
    target.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".windows-to-vm-agent-adapter.", dir=target.parent))
    old = None
    try:
        for name, content in files.items():
            path = staging / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
            path.chmod(0o755 if name == "cvm" else 0o644)
        (staging / MARK).write_text(json.dumps({"version": version, "files": sorted(files)}) + "\n")
        staging.chmod(0o755)
        # A copy that does not work never replaces one that does.
        works(staging / "cvm", version)
        if target.exists():
            old = Path(tempfile.mkdtemp(prefix=".windows-to-vm-agent-adapter.", dir=target.parent)) / "old"
            target.rename(old)
        try:
            staging.rename(target)
        except OSError:
            if old:
                old.rename(target)
                old.parent.rmdir()
                old = None
            raise
    finally:
        for left in (staging, old.parent if old else None):
            if left and left.exists():
                shutil.rmtree(left)
    return target / "cvm"


def works(command, version):
    """Start the tools once. This needs the adapter on Windows, but no test VM."""
    ask = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
           {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}]
    ran = subprocess.run([str(command), "tools"], input="".join(json.dumps(m) + "\n" for m in ask), stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, timeout=40, text=True, cwd=Path.home(),
                         env={k: v for k, v in os.environ.items() if k != "CVM_CLIENT"})
    replies = {m.get("id"): m.get("result", {}) for m in map(json.loads, ran.stdout.splitlines())}
    if replies.get(1, {}).get("serverInfo", {}).get("version") != version or not replies.get(2, {}).get("tools"):
        raise Refused("Linux started the adapter on Windows, but got no right answer. Choose Try again. If this stays, restart this PC."
                      + (f"\n\nIt answered: {ran.stdout[:200]}" if ran.stdout else ""))


def named(sessions):
    """What the user calls these sessions. The installed tools know where Linux has the names."""
    script = place() / "src/names.py"
    if not script.is_file():
        return {"names": {}}
    module = {"__name__": "names"}
    exec(compile(script.read_text("utf-8"), str(script), "exec"), module)
    return {"names": module["names"](set(sessions))}


def request(action, version="", payload=None, sessions=None):
    if sys.version_info < (3, 8):
        raise Refused("This Linux needs Python 3.8 or later. Install it, then try again.")
    if os.getuid() == 0:
        raise Refused("This Linux starts as root. Set your own user as the default user, then try again.")
    missing = [name for name in ("bash", "wslpath", "cmd.exe") if not shutil.which(name)]
    if missing:
        raise Refused("This Linux cannot start Windows programs. Missing: " + ", ".join(missing) + ".")
    if action == "names":
        return named(sessions or [])
    found = programs()
    command = place() / "cvm"
    if action == "check":
        try:
            now = json.loads((place() / MARK).read_text())["version"]
            if not all((place() / name).is_file() for name in REQUIRED):
                now = ""
        except (OSError, ValueError, KeyError):
            now = ""
        return {"version": now, "agents": {AGENTS[n]: registered(n, p, command) for n, p in found.items()}}
    if action == "install":
        command = install({name: base64.b64decode(data, validate=True) for name, data in payload.items()}, version)
        for name, path in found.items():
            register(name, path, command)
        return {"version": version, "agents": {AGENTS[n]: "yes" for n in found}}
    if action == "remove":
        for name, path in found.items():
            if registered(name, path, command) == "yes":
                agent(path, "remove", *(["--scope", "user"] if name == "claude" else []), NAME)
        if (place() / MARK).is_file():
            shutil.rmtree(place())
        return {"version": "", "agents": {AGENTS[n]: "no" for n in found}}
    raise Refused("Unknown step.")


def main(encoded):
    try:
        result = request(**json.loads(base64.b64decode(encoded)))
    except Refused as problem:
        result = {"error": str(problem)}
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as problem:
        result = {"error": f"The Linux part stopped ({type(problem).__name__}: {problem})."}
    print("\n" + json.dumps(result, ensure_ascii=True))
