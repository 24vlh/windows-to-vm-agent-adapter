"""Copy the tested setup into an empty release folder and write its checksum."""

import argparse
from hashlib import sha256
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pc  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
NAME = "WindowsToVmAgentAdapter.msi"
SUMS = "SHA256SUMS.txt"
# build.cmd puts the controller into both programs.
CONTROLLER = tuple(
    f"src/{name}.ps1" for name in
    ("State", "HyperV", "Guest", "Lifecycle", "Exchange", "Desktop", "Helper", "Free", "Controller")
)
PROGRAMS = {
    "cvm.exe": CONTROLLER + ("windows/Tools.json",),
    "WindowsToVmAgentAdapter.exe": CONTROLLER + ("windows/Prepare.ps1", "windows/Linux.py", "cvm", "src/client.py", "src/names.py"),
}


def unpack(setup):
    """The programs in the setup, as Windows unpacks them. Nothing is installed."""
    with tempfile.TemporaryDirectory(prefix="adapter-", dir=pc.temporary()) as folder:
        copy, out = Path(folder) / NAME, Path(folder) / "out"
        shutil.copyfile(setup, copy)
        done = subprocess.run([str(pc.SYSTEM / "System32/msiexec.exe"), "/a", pc.windows(copy), "/qn", "TARGETDIR=" + pc.windows(folder) + "\\out"], cwd=folder)
        if done.returncode:
            raise ValueError(f"Windows cannot unpack this setup (code {done.returncode}).")
        found = {path.name: path.read_bytes() for path in out.rglob("*.exe")}
    if set(found) != set(PROGRAMS):
        raise ValueError("Expected exactly the two programs of the adapter.")
    return found


def check(programs):
    """Refuse programs that were not built from this source tree."""
    engine = (ROOT / "windows/Engine.cs").read_text(encoding="utf-8")
    version = re.search(r'public const string Version = "(\d+\.\d+\.\d+)";', engine)[1]
    major, minor, patch = map(int, version.split("."))
    numbers = (major << 16 | minor, patch << 16)
    fixed = struct.pack("<6I", 0xFEEF04BD, 0x10000, *numbers, *numbers)
    label = ("FileVersion\0\0" + version + ".0\0").encode("utf-16le")
    for program, carried in PROGRAMS.items():
        image = programs[program]
        if image[:2] != b"MZ" or len(image) < 64:
            raise ValueError(f"{program} is no Windows program.")
        header = struct.unpack_from("<I", image, 60)[0]
        if image[header:header + 6] != b"PE\0\0\x64\x86":
            raise ValueError(f"{program} is no 64-bit Windows program.")
        if image.count(fixed) != 1 or image.count(label) != 1:
            raise ValueError(f"Expected version {version} in {program}.")
        for name in carried:
            data = (ROOT / name).read_bytes()
            if image.count(struct.pack("<I", len(data)) + data) != 1:
                raise ValueError(f"{program} has another {name}.")
    return version


def build(setup, destination):
    if setup.name != NAME or setup.is_symlink() or not setup.is_file():
        raise ValueError(f"Supply the tested {NAME}.")
    if any(destination.iterdir()):
        raise FileExistsError("Use an empty release folder.")
    check(unpack(setup))
    image = setup.read_bytes()
    line = f"{sha256(image).hexdigest()}  {NAME}\n"
    with (destination / NAME).open("xb") as out:
        out.write(image)
    with (destination / SUMS).open("xb") as out:
        out.write(line.encode("ascii"))
    print(line, end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("setup", type=Path)
    parser.add_argument("destination", type=Path, help="existing empty folder")
    args = parser.parse_args()
    build(args.setup, args.destination)
