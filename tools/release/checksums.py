"""Check the assets produced by this run and hash the complete draft package set."""

import argparse
import hashlib
import re
import shutil
from pathlib import Path


PACKAGES = {
    "linux": {"CLI-Linux-x64.tar.gz", "Desktop-Linux-x64.tar.gz", "Desktop-Linux-x64.deb", "SelfHost-Linux-x64.tar.gz"},
    "windows": {"CLI-Windows-x64.zip", "Desktop-Windows-x64.zip", "Desktop-Windows-x64-Setup.exe", "SelfHost-Windows-x64.zip"},
    "macos-arm64": {"Desktop-macOS-arm64.zip", "Desktop-macOS-arm64.pkg"},
    "macos-x64": {"Desktop-macOS-x64.zip", "Desktop-macOS-x64.pkg"},
    "mobile": {"Android-ARM64-Preview.apk", "iOS-Unsigned.zip"},
    "web": {"Web.zip", "Pi-Extension.tgz"},
}
ALL = set().union(*PACKAGES.values())
TARGETS = {
    "all": ALL,
    "no-windows": ALL - PACKAGES["windows"],
    "linux": PACKAGES["linux"],
    "macos-all": PACKAGES["macos-arm64"] | PACKAGES["macos-x64"],
    "macos-arm64": PACKAGES["macos-arm64"],
    "macos-x64": PACKAGES["macos-x64"],
}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def collect(tag, platforms, incoming, previous, output):
    match = re.fullmatch(r"v(\d+\.\d+\.\d+)(?:-preview\.[1-9]\d*)?", tag)
    if not match:
        raise ValueError("Invalid release tag")
    prefix = f"Twinsill-{match[1]}-"
    expected = {prefix + name for name in TARGETS[platforms]}
    sidecars = {name + ".sha256" for name in expected if "-macOS-" in name and name.endswith(".zip")}
    allowed = expected | sidecars
    files = {}
    for path in incoming.rglob("*"):
        if path.is_dir():
            continue
        if path.name not in allowed or path.is_symlink() or not path.stat().st_size:
            raise ValueError(f"Unexpected or empty asset: {path.name}")
        if path.name in files:
            raise ValueError(f"Duplicate asset: {path.name}")
        files[path.name] = path
    missing = allowed - files.keys()
    if missing:
        raise ValueError(f"Missing release assets: {sorted(missing)}")

    # Rebuild the manifest from bytes, never from a previous manifest. Keep
    # untouched draft assets out of the upload so their URLs do not change.
    packages = {p.name: p for p in previous.glob(prefix + "*") if p.name[len(prefix):] in ALL}
    packages.update({name: files[name] for name in expected})
    hashes = {name: digest(path) for name, path in sorted(packages.items())}
    for name in sidecars:
        archive = name.removesuffix(".sha256")
        if files[name].read_text(encoding="ascii").split() != [hashes[archive], archive]:
            raise ValueError(f"Invalid macOS checksum: {name}")
    output.mkdir()
    for name, path in files.items():
        shutil.copyfile(path, output / name)
    with (output / "SHA256SUMS.txt").open("x", encoding="ascii", newline="\n") as manifest:
        for name, value in hashes.items():
            manifest.write(f"{value}  {name}\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("platforms", choices=TARGETS)
    for directory in ("incoming", "previous", "output"):
        parser.add_argument(directory, type=Path)
    args = parser.parse_args()
    collect(**vars(args))
