"""Exercise the current and previous desktop bindings with both native libraries."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous_checkout", type=Path)
    parser.add_argument("previous_library", type=Path)
    parser.add_argument("current_library", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    previous = args.previous_checkout.resolve(strict=True)
    libraries = [path.resolve(strict=True) for path in
                 (args.previous_library, args.current_library)]
    if previous == root or libraries[0].samefile(libraries[1]):
        parser.error("specify two separate desktop trees and libraries")
    flutter = shutil.which("flutter")
    if not flutter:
        parser.error("Flutter SDK not found")

    def exercise(checkout, library, profile, phase=""):
        print(f"Client {checkout} with {library} ({phase or 'fresh'})", flush=True)
        subprocess.run(
            [flutter, "test", "--no-pub", "-r", "expanded",
             f"--dart-define=NEXDESK_CORE_LIBRARY={library}",
             f"--dart-define=NEXDESK_TEST_ROLLBACK={phase}",
             str(Path(__file__).with_name("ffi_test.dart").resolve())],
            cwd=checkout / "apps/desktop", check=True,
            env={**os.environ, "NEXDESK_DATA_DIR": profile},
        )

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
