"""Create portable Twinsill desktop and standalone CLI archives from one build."""

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from notices import ROOT


def package(bundle, native, runtime):
    windows = sys.platform == "win32"
    if not windows and not sys.platform.startswith("linux"):
        raise ValueError("use package-macos.sh on macOS")
    platform = "Windows" if windows else "Linux"
    target = "x86_64-pc-windows-msvc" if windows else "x86_64-unknown-linux-gnu"
    suffix = ".exe" if windows else ""
    core = "nexdesk_ffi.dll" if windows else "libnexdesk_ffi.so"
    manifest = (ROOT / "apps/desktop/pubspec.yaml").read_text(encoding="utf-8")
    version = re.search(r"^version: (\d+\.\d+\.\d+)(?:\+\d+)?$", manifest, re.MULTILINE)
    if not version:
        raise ValueError("expected a version in apps/desktop/pubspec.yaml")

    destination = ROOT / "target" / f"release-{version[1]}"
    destination.mkdir(parents=True, exist_ok=True)
    archive_type = "zip" if windows else "gztar"
    file_extension = ".zip" if windows else ".tar.gz"
    output = destination / f"Twinsill-{version[1]}-Desktop-{platform}-x64{file_extension}"
    cli_output = destination / f"Twinsill-{version[1]}-CLI-{platform}-x64{file_extension}"
    for path in (output, cli_output):
        if path.exists():
            raise FileExistsError(path)

    files = {f"twinsill_desktop{suffix}": bundle / f"twinsill_desktop{suffix}"}
    for name in (f"twinsill-agent{suffix}", f"twinsill-cli{suffix}", core):
        files[name] = native / name
    cli_files = [f"twinsill-cli{suffix}"]
    extra_notices = []
    if windows:
        files["twinsill-service.exe"] = native / "twinsill-service.exe"
        extra_notices = [
            "--extra", "twinsill-service.exe (nexdesk-service, Apache-2.0)",
            str(ROOT / "LICENSE"),
        ]
        files["flutter_windows.dll"] = bundle / "flutter_windows.dll"
        if runtime is None:
            raise ValueError("supply the Visual C++ redistributable DLL directory")
        for name in ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"):
            files[name] = runtime / name
            cli_files.append(name)

    with tempfile.TemporaryDirectory(dir=destination, prefix="desktop-") as temporary:
        scratch = Path(temporary)
        staged = scratch / "payload"
        staged.mkdir()
        for name, source in files.items():
            shutil.copy2(source, staged / name)
        shutil.copytree(bundle / "data", staged / "data")
        if not windows:
            shutil.copytree(bundle / "lib", staged / "lib")
        cli = scratch / "cli"
        cli.mkdir()
        for name in cli_files:
            shutil.copy2(staged / name, cli / name)
        shutil.copy2(ROOT / "LICENSE", cli / "LICENSE")
        subprocess.run(
            [sys.executable, str(ROOT / "tools/release/notices.py"),
             str(cli / "THIRD-PARTY-NOTICES.txt"), "--rust-target", target],
            cwd=ROOT,
            check=True,
        )
        subprocess.run(
            [sys.executable, str(ROOT / "tools/release/notices.py"),
             str(staged / "THIRD-PARTY-NOTICES.txt"), "--rust-target", target, "--flutter",
             "--extra", "Twinsill bundled fonts", str(ROOT / "apps/desktop/assets/fonts/LICENSE.txt"),
             *extra_notices],
            cwd=ROOT,
            check=True,
        )
        # A Windows rename preserves the ACL, so create the ZIPs beside their final paths.
        pending = {}
        try:
            for source, path in ((staged, output), (cli, cli_output)):
                base = destination / f".{scratch.name}-{source.name}"
                pending[path] = Path(f"{base}{file_extension}")
                shutil.make_archive(str(base), archive_type, source)
            for path, archive in pending.items():
                archive.rename(path)
        finally:
            for archive in pending.values():
                archive.unlink(missing_ok=True)
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="Flutter release directory")
    parser.add_argument("native", type=Path, help="Cargo release directory")
    parser.add_argument("--runtime", type=Path, help="Microsoft VC x64 CRT directory")
    args = parser.parse_args()
    try:
        print(package(args.bundle.resolve(), args.native.resolve(), args.runtime))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")
