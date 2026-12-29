"""Exercise the current and previous desktop bindings with both native libraries."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous_checkout", type=Path, nargs="?")
    parser.add_argument("previous_library", type=Path, nargs="?")
    parser.add_argument("current_library", type=Path, nargs="?")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    if any(vars(args).values()) and not all(vars(args).values()):
        parser.error("supply all three paths for a rollback test or none for the current core")
    names = {"win32": "nexdesk_ffi.dll", "darwin": "libnexdesk_ffi.dylib"}
    default = root / "target" / "debug" / names.get(sys.platform, "libnexdesk_ffi.so")
    current = (args.current_library or default).resolve(strict=True)
    flutter = shutil.which("flutter")
    if not flutter:
        parser.error("Flutter SDK not found")

    def exercise(checkout, library, profile, phase=""):
        print(f"Client {checkout} with {library} ({phase or 'fresh'})", flush=True)
        subprocess.run(
            [flutter, "test", "--no-pub", "-r", "expanded",
             f"--dart-define=NEXDESK_CORE_LIBRARY={library}",
             f"--dart-define=NEXDESK_TEST_ACCOUNT={'true' if library == current else 'false'}",
             f"--dart-define=NEXDESK_TEST_ROLLBACK={phase}",
             str(Path(__file__).with_name("ffi_test.dart").resolve())],
            cwd=checkout / "apps/desktop", check=True,
            env={**os.environ, "NEXDESK_DATA_DIR": profile},
        )

    if not args.previous_checkout:
        with tempfile.TemporaryDirectory() as profile:
            exercise(root, current, profile)
        return

    previous = args.previous_checkout.resolve(strict=True)
    libraries = [args.previous_library.resolve(strict=True), current]
    if previous == root or libraries[0].samefile(libraries[1]):
        parser.error("specify two separate desktop trees and libraries")
    for checkout in (previous, root):
        for library in libraries:
            with tempfile.TemporaryDirectory() as profile:
                exercise(checkout, library, profile)

    # Separate processes share only the persisted profile, just like a rollback.
    with tempfile.TemporaryDirectory() as profile:
        exercise(root, libraries[1], profile, "write")
        exercise(previous, libraries[0], profile, "previous")
        exercise(root, libraries[1], profile, "reopen")


if __name__ == "__main__":
    main()
