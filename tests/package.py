"""Check a release folder against the tested setup and this source tree."""

import argparse
from hashlib import sha256
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
import package  # noqa: E402


def check_refusals(programs, version):
    """Damage one place at a time, and leave everything else as it is."""
    def refuse(program, offset, label):
        changed = bytearray(programs[program])
        changed[offset] ^= 1
        try:
            package.check({**programs, program: bytes(changed)})
        except ValueError:
            return
        raise SystemExit(f"Accepted a different {label} in {program} at byte {offset}.")

    field = "FileVersion\0\0".encode("utf-16le")
    for program, carried in package.PROGRAMS.items():
        image = programs[program]
        for name in carried:
            refuse(program, image.index((package.ROOT / name).read_bytes()), name)
        refuse(program, image.index(field + (version + ".0\0").encode("utf-16le")) + len(field), "file version")
        refuse(program, int.from_bytes(image[60:64], "little") + 4, "architecture")


def verify(setup, directory):
    names = {package.NAME, package.SUMS}
    files = list(directory.iterdir())
    if {p.name for p in files} != names or any(p.is_symlink() for p in files):
        raise SystemExit("Expected only the setup and its checksum.")
    image = (directory / package.NAME).read_bytes()
    if image != setup.read_bytes():
        raise SystemExit("The release differs from the tested setup.")
    line = f"{sha256(image).hexdigest()}  {package.NAME}\n"
    if (directory / package.SUMS).read_bytes() != line.encode("ascii"):
        raise SystemExit("Wrong checksum.")
    programs = package.unpack(directory / package.NAME)
    version = package.check(programs)
    check_refusals(programs, version)
    print(f"Verified release {version}: one setup, its checksum and the source files that it carries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("setup", type=Path)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    verify(args.setup, args.directory)
