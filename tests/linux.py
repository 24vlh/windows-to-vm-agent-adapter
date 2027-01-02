"""Check the Linux part of the installer with stand-in agents in a scratch home."""
import base64
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("linux", root / "windows/Linux.py")
linux = importlib.util.module_from_spec(spec)
spec.loader.exec_module(linux)

scratch = Path(sys.argv[1]).resolve()
home, tools = scratch / "User Ω home", scratch / "tools"
home.mkdir()
tools.mkdir()
AGENT = '''#!/usr/bin/python3
# Keeps its servers in a file, as the real commands do.
import json, os, sys
store = os.path.join(os.environ["HOME"], os.path.basename(sys.argv[0]) + ".json")
servers = json.load(open(store)) if os.path.exists(store) else {}
verb, rest = sys.argv[2], sys.argv[3:]
if rest[:1] == ["--scope"]:
    rest = rest[2:]
if verb == "get":
    if rest[0] not in servers: sys.exit(1)
    print("  command:", servers[rest[0]][0]); print("  args:", *servers[rest[0]][1:]); sys.exit(0)
if verb == "add":
    if os.path.exists(os.path.join(os.environ["HOME"], "refuse")): sys.exit(1)
    assert rest[1] == "--"; servers[rest[0]] = rest[2:]
if verb == "remove": del servers[rest[0]]
json.dump(servers, open(store, "w"))
'''
for name in ("codex", "claude"):
    (tools / name).write_text(AGENT)
for name in ("wslpath", "cmd.exe"):
    (tools / name).write_text("#!/bin/sh\n")
for path in tools.iterdir():
    path.chmod(0o755)
(home / ".bashrc").write_text(f'echo noise from the shell\nPATH="{tools}:$PATH"\n')
(home / ".bash_profile").write_text(". ~/.bashrc\n")


def client(version):
    return f'''#!/usr/bin/python3
import json, sys
assert sys.argv[1:] == ["tools"]
for line in sys.stdin:
    m = json.loads(line)
    r = {{"serverInfo": {{"version": "{version}"}}}} if m["method"] == "initialize" else {{"tools": [1]}}
    print(json.dumps({{"id": m["id"], "result": r}}), flush=True)
'''.encode()


def call(action, version="1.0.0", files=None, user=1000, sessions=None):
    data = {"action": action, "version": version, "payload": {k: base64.b64encode(v).decode() for k, v in (files or {}).items()}, "sessions": sessions}
    out = io.StringIO()
    with patch.object(os, "getuid", return_value=user), contextlib.redirect_stdout(out):
        linux.main(base64.b64encode(json.dumps(data).encode()))
    return json.loads(out.getvalue().strip().splitlines()[-1])


os.environ.update(HOME=str(home), PATH=f"{tools.parent / 'shell'}:/usr/bin:/bin")
(scratch / "shell").mkdir()
for name in ("wslpath", "cmd.exe"):
    (scratch / "shell" / name).symlink_to(tools / name)
folder = home / ".local/share/windows-to-vm-agent-adapter"
one = {"cvm": client("1.0.0"), "src/client.py": b"one", "src/names.py": b"stub", "gone.txt": b"old"}
two = {"cvm": client("2.0.1"), "src/client.py": b"two", "src/names.py": b"stub"}

assert linux.programs() == {"codex": str(tools / "codex"), "claude": str(tools / "claude")}, "never the real agents"
assert "root" in call("check", user=0)["error"]
assert call("check") == {"version": "", "agents": {"Codex": "no", "Claude Code": "no"}}
assert not folder.exists(), "a check writes nothing"
assert call("install", files=one) == {"version": "1.0.0", "agents": {"Codex": "yes", "Claude Code": "yes"}}
assert json.loads((home / "claude.json").read_text()) == {"testvm": [str(folder / "cvm"), "tools"]}
assert call("check") == {"version": "1.0.0", "agents": {"Codex": "yes", "Claude Code": "yes"}}
assert call("install", files=one)["version"] == "1.0.0", "a repeat changes nothing"

# A version marker alone cannot prove that every file is there. Try the real
# launcher with stand-in Windows.
(folder / "src/names.py").unlink()
assert call("check")["version"] == ""
current = {name: (root / name).read_bytes() for name in linux.REQUIRED}
missing = {k: v for k, v in current.items() if k != "src/names.py"}
assert "required Linux part" in call("install", "1.1.1", missing)["error"]
assert (folder / "cvm").read_bytes() == one["cvm"]
windows = scratch / "mock.exe"
windows.write_bytes(client("1.1.1"))
windows.chmod(0o755)
(scratch / "shell/cmd.exe").write_text("#!/bin/sh\necho mock\n")
(scratch / "shell/wslpath").write_text('#!/bin/sh\nprintf "%s\\n" "$MOCK_WINDOWS"\n')
os.environ["MOCK_WINDOWS"] = str(windows)
assert call("install", "1.1.1", current)["version"] == "1.1.1"
assert all((folder / name).read_bytes() == data for name, data in current.items())
assert call("check")["version"] == "1.1.1"
assert "src/names.py" in json.loads((folder / linux.MARK).read_text())["files"]
(folder / "src/names.py").unlink()
assert call("check")["version"] == "" and call("names", sessions=["a"]) == {"names": {}}
assert call("install", "1.1.1", current)["version"] == "1.1.1"
(home / ".codex").mkdir()
(home / ".codex/session_index.jsonl").write_text('{"id": "a", "thread_name": "Library"}\n')
assert call("names", sessions=["a", "b"]) == {"names": {"a": "Library"}}

assert call("install", "2.0.1", two)["version"] == "2.0.1"
assert (folder / "src/client.py").read_bytes() == b"two" and not (folder / "gone.txt").exists()
assert "no right answer" in call("install", "2.0.2", two)["error"], "the copy must answer with its version"
assert call("check")["version"] == "2.0.1", "a copy that does not work never replaces a working one"
assert sorted(p.name for p in folder.parent.iterdir()) == ["windows-to-vm-agent-adapter"], "no staging folder stays behind"

(home / "codex.json").write_text(json.dumps({"testvm": ["/other/program"]}))
assert call("check")["agents"]["Codex"] == "other"
assert "codex mcp remove testvm" in call("install", "2.0.1", two)["error"]
assert json.loads((home / "codex.json").read_text()) == {"testvm": ["/other/program"]}, "foreign tools stay"
(home / "codex.json").unlink()
(home / "refuse").write_text("")
assert "did not accept" in call("install", "2.0.1", two)["error"]
(home / "refuse").unlink()
assert call("install", "2.0.1", two)["agents"] == {"Codex": "yes", "Claude Code": "yes"}

assert call("remove")["agents"] == {"Codex": "no", "Claude Code": "no"}
assert not folder.exists() and json.loads((home / "codex.json").read_text()) == {}
folder.mkdir()
(folder / "mine.txt").write_text("own file")
assert "other files" in call("install", "2.0.1", two)["error"]
call("remove")
assert (folder / "mine.txt").read_text() == "own file", "a folder of the user stays"
shutil.move(tools / "claude", scratch / "claude")
linux.programs = lambda: {"codex": str(tools / "codex")}
(folder / "mine.txt").unlink()
folder.rmdir()
assert call("install", "2.0.1", two)["agents"] == {"Codex": "yes"}, "one agent alone is enough"
print("Verified the Linux part: check, install, update, repeat, foreign tools, refusal and removal")
