"""Say who has each test VM and who waits for one, with the names that the user gave the sessions.

The adapter in Windows keeps the line. It knows only the IDs of the sessions.
"""
import contextlib
import json
import os
from pathlib import Path
import subprocess
import sys


def names(wanted):
    """What the user calls these sessions in Claude Code and Codex, as far as they say it."""
    found, home = {}, Path.home()
    for file in (Path(os.environ.get("CLAUDE_CONFIG_DIR") or home / ".claude") / "sessions").glob("*.json"):
        with contextlib.suppress(OSError, ValueError, AttributeError):
            one = json.loads(file.read_text("utf-8"))
            session, name, at = one.get("sessionId"), one.get("name"), one.get("updatedAt") or 0
            # One session can have several records. The newest has its present name.
            if session in wanted and isinstance(name, str) and name and (session not in found or at >= found[session][0]):
                found[session] = (at, name)
    with contextlib.suppress(OSError):
        for text in (Path(os.environ.get("CODEX_HOME") or home / ".codex") / "session_index.jsonl").read_text("utf-8", "replace").splitlines():
            with contextlib.suppress(ValueError, AttributeError):
                one = json.loads(text)
                if one.get("id") in wanted and isinstance(one.get("thread_name"), str) and one["thread_name"]:
                    found[one["id"]] = (0, one["thread_name"])
    return {session: name for session, (_, name) in found.items()}


def main(client):
    done = subprocess.run([client, "waiting"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=False)
    try:
        reply = json.loads(done.stdout)
        places = [one for part in ("using", "waiting") for one in reply["result"][part]]
    except (ValueError, KeyError, TypeError):
        # A refusal goes to the caller as it is.
        sys.stdout.buffer.write(done.stdout)
        return done.returncode
    called = names({one["session"] for one in places})
    for one in places:
        one["name"] = called.get(one["session"], "")
    print(json.dumps(reply))
    return done.returncode


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1]))
