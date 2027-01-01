"""The Windows PC on which a script works: Windows itself, or the one around this Linux in WSL."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile

NATIVE = sys.platform == "win32"
SYSTEM = Path(os.environ["SystemRoot"]) if NATIVE else Path("/mnt/c/Windows")


def windows(path):
    """The path as Windows programs take it."""
    if NATIVE:
        return str(path)
    return subprocess.run(["wslpath", "-w", str(path)], capture_output=True, text=True, check=True).stdout.strip()


def temporary():
    """The user's folder for temporary files in Windows."""
    if NATIVE:
        return Path(tempfile.gettempdir()).resolve()
    where = subprocess.run([str(SYSTEM / "System32/cmd.exe"), "/d", "/c", "echo %TEMP%"], stdin=subprocess.DEVNULL, capture_output=True, text=True, cwd=SYSTEM, check=True).stdout.strip()
    return Path(subprocess.run(["wslpath", "-u", where], capture_output=True, text=True, check=True).stdout.strip())
