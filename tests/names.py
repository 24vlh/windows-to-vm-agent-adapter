"""Check what the launcher adds to the line that Windows keeps: the names of the sessions."""
import json
import os
from pathlib import Path
import subprocess
import sys

scratch, root = Path(sys.argv[1]).resolve(), Path(sys.argv[2] if len(sys.argv) > 2 else Path(__file__).resolve().parents[1])
home, other = scratch / "home", scratch / "other"
told = {"ok": True, "code": "ok", "result": {
    "using": [{"vm": "ONE", "agent": "Codex", "session": "runs", "since": "2027-01-01 04:00", "mine": False}],
    "waiting": [{"vm": "ONE", "place": 1, "agent": "Claude Code", "session": "next", "since": "", "mine": True},
                {"vm": "ONE", "place": 2, "agent": "My script", "session": "last", "since": "", "mine": False}]}}
client = scratch / "windows.py"
client.write_text("#!/usr/bin/python3\nimport os, sys\nassert sys.argv[1:] == ['waiting'], sys.argv\nprint(os.environ['SAID'])\nsys.exit(int(os.environ.get('CODE', '0')))\n")
client.chmod(0o755)
# cvm looks for the tool of WSL before it does anything.
(scratch / "bin").mkdir()
(scratch / "bin/wslpath").write_text("#!/bin/sh\n")
(scratch / "bin/wslpath").chmod(0o755)


def waiting(said=told, **more):
    done = subprocess.run([root / "cvm", "waiting"], capture_output=True, text=True,
                          env={"PATH": f"{scratch / 'bin'}:/usr/bin:/bin", "HOME": str(home), "CVM_CLIENT": str(client), "SAID": said if isinstance(said, str) else json.dumps(said), **more})
    assert not done.stderr, done.stderr
    return done.returncode, done.stdout


def names(**more):
    code, text = waiting(**more)
    result = json.loads(text)["result"]
    assert code == 0 and [{key: value for key, value in one.items() if key != "name"} for one in result["using"] + result["waiting"]] == told["result"]["using"] + told["result"]["waiting"], "Windows decides the order"
    return [one["name"] for one in result["using"] + result["waiting"]]


assert names() == ["", "", ""], "a session without a name stays in the list"
for folder in (home / ".claude/sessions", home / ".codex", other / "sessions"):
    folder.mkdir(parents=True)
(home / ".claude/sessions/1.json").write_text(json.dumps({"sessionId": "next", "name": "Old name", "updatedAt": 1}))
(home / ".claude/sessions/2.json").write_text(json.dumps({"sessionId": "next", "name": "New name", "updatedAt": 2}))
(home / ".claude/sessions/3.json").write_text("damaged")
(home / ".claude/sessions/4.json").write_text(json.dumps({"sessionId": "nobody", "name": "Private", "updatedAt": 3}))
(home / ".codex/session_index.jsonl").write_text('damaged\n{"id": "runs", "thread_name": "Before"}\n{"id": "runs", "thread_name": "Library"}\n{"id": "nobody", "thread_name": "Private"}\n')
assert names() == ["Library", "New name", ""] and "Private" not in waiting()[1], "the newest names, and no other session"
(other / "sessions/1.json").write_text(json.dumps({"sessionId": "last", "name": "Elsewhere", "updatedAt": 1}))
assert names(CLAUDE_CONFIG_DIR=str(other), CODEX_HOME=str(other)) == ["", "", "Elsewhere"]
# A refusal and an answer that nobody can read reach the caller as they are.
for said in ('{"ok":false,"code":"service_timeout","message":"No request was sent."}', "no answer"):
    assert waiting(said, CODE="1") == (1, said + "\n")
print("ok the line shows the names that the user gave the sessions, and refusals stay as they are")
