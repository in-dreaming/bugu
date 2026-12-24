#!/usr/bin/env python3
"""Install only the pinned official x86-64 Zig used by the SME baseline."""
import argparse
import hashlib
from pathlib import Path
import platform
import subprocess
import tarfile
import urllib.request
import zipfile

VERSION = "0.16.0"
ARCHIVES = {
    "Linux": ("tar.xz", 55478392, "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"),
    "Windows": ("zip", 97217739, "68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e"),
}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("destination", type=Path)
    args = p.parse_args()
    system = platform.system()
    if system not in ARCHIVES or platform.machine().lower() not in ("amd64", "x86_64"):
        p.error("only native Linux/Windows x86-64 are supported by this baseline")
    extension, size, expected = ARCHIVES[system]
    folder = f"zig-x86_64-{system.lower()}-{VERSION}"
    root = args.destination.resolve()
    root.mkdir(parents=True, exist_ok=False)
    archive = root / f"{folder}.{extension}"
    url = f"https://ziglang.org/download/{VERSION}/{archive.name}"
    # Verify pinned size and SHA before extracting. Never use unverified binaries.
    digest = hashlib.sha256()
    length = 0
    with urllib.request.urlopen(url, timeout=120) as response, archive.open("xb") as f:
        while block := response.read(1024 * 1024):
            length += len(block)
            if length > size:
                raise RuntimeError("official archive exceeded pinned size")
            digest.update(block)
            f.write(block)
    if length != size or digest.hexdigest() != expected:
        raise RuntimeError("official archive identity mismatch")
    if extension == "zip":
        with zipfile.ZipFile(archive) as z:
            for entry in z.infolist():
                relative = Path(entry.filename)
                if relative.is_absolute() or ".." in relative.parts or not relative.parts or relative.parts[0] != folder:
                    raise RuntimeError("unexpected archive entry")
            z.extractall(root)
    else:
        with tarfile.open(archive) as t:
            t.extractall(root, filter="data")
    zig = root / folder / ("zig.exe" if system == "Windows" else "zig")
    version = subprocess.check_output([str(zig), "version"], text=True).strip()
    if version != VERSION:
        raise RuntimeError("installed Zig version mismatch")
    print(zig)


if __name__ == "__main__":
    main()
