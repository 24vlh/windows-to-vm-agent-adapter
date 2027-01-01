"""Validate the receipts of guest commands."""

import json
import subprocess
import sys


def receipt(reply, status):
    if status == 1 and reply["ok"] is False and isinstance(reply["code"], str):
        return reply
    value = reply["result"]["exitCode"]
    # Windows PowerShell 5.1 can serialize a remote integer together with
    # remoting properties. Never forward the machine or runspace labels.
    if isinstance(value, dict):
        value = value["value"]
    if type(value) is not int or not -(2**31) <= value < 2**31:
        raise ValueError
    ok = value == 0
    code = "ok" if ok else "guest_failed"
    if reply["ok"] is not ok or reply["code"] != code or status != (0 if ok else 3):
        raise ValueError
    result = {"exitCode": value}
    # Present only when the script printed something.
    if "output" in reply["result"]:
        text, name, cut = (reply["result"][key] for key in ("output", "outputFile", "truncated"))
        if not isinstance(text, str) or not isinstance(name, str) or not isinstance(cut, bool):
            raise ValueError
        result.update(output=text, outputFile=name, truncated=cut)
    return {"ok": ok, "code": code, "result": result}


def call(client, *args):
    proc = subprocess.run([client, *args], stdout=subprocess.PIPE, check=False)
    reply = json.loads(proc.stdout)
    if not isinstance(reply, dict):
        raise ValueError
    return reply, proc.returncode


def invoke(client, action, *args):
    response, status = call(client, action, *args)
    return receipt(response, status), status


if __name__ == "__main__":
    try:
        result, status = invoke(*sys.argv[1:])
    except (ValueError, KeyError, TypeError, OSError, AttributeError, subprocess.SubprocessError):
        status = 1
        result = {"ok": False, "code": "invalid_receipt",
                  "message": "Check status and preserve evidence before retrying."}
    sys.stdout.reconfigure(encoding="utf-8")
    print(json.dumps(result, separators=(",", ":"), ensure_ascii=False))
    sys.exit(status)
