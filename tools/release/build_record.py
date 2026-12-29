"""Build and test the native pair, Web core and both sites from one fresh snapshot."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
INPUTS = ("Cargo.toml", "Cargo.lock", "apps", "crates", "native", "tools")
WEB = ("nexdesk_core.js", "nexdesk_core.d.ts", "nexdesk_core_bg.wasm", "nexdesk_core_bg.wasm.d.ts")
SITES = ("web", "ops-web")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def source_digest(root, names):
    entries = [(name, digest(root / name)) for name in sorted(names)]
    return hashlib.sha256(json.dumps(entries, separators=(",", ":")).encode()).hexdigest()


def version(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, encoding="utf-8").strip()


def snapshot(output):
    # Only Git-listed inputs, including intent-to-add files. Never copy local
    # profiles, signing secrets, build trees or package caches from the checkout.
    missing = version("git", "ls-files", "--others", "--exclude-standard", "--", *INPUTS)
    if missing:
        raise ValueError(f"Untracked build inputs (review before building): {missing}")
    names = version("git", "ls-files", "-z", "--", *INPUTS).rstrip("\0").split("\0")
    commit = version("git", "rev-parse", "HEAD")
    dirty = bool(version("git", "status", "--porcelain"))
    output.mkdir(parents=True)
    for name in names:
        path = ROOT / name
        if not path.is_file() or path.is_symlink() or not path.resolve().is_relative_to(ROOT):
            raise ValueError(f"Expected regular source file: {name}")
        dest = output / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, dest)
    source = source_digest(output, names)
    if source != source_digest(ROOT, names) or commit != version("git", "rev-parse", "HEAD"):
        raise ValueError("Sources changed while exporting")
    return {"commit": commit, "dirty": dirty, "source_sha256": source, "source_files": len(names)}


def components():
    if sys.platform == "win32":
        return "twinsill-agent.exe", "nexdesk_ffi.dll"
    return "twinsill-agent", "libnexdesk_ffi." + ("dylib" if sys.platform == "darwin" else "so")


def hashes(folder):
    result = {}
    names = [*components(), *WEB]
    for site in SITES:
        root = folder / site
        if root.is_symlink() or not (root / "index.html").is_file():
            raise ValueError(f"Missing or invalid site: {site}")
        for path in sorted(root.rglob("*")):
            if path.is_symlink():
                raise ValueError(f"Unexpected link in {site}: {path}")
            if path.is_file():
                names.append(path.relative_to(folder).as_posix())
    for name in names:
        path = folder / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Missing or invalid artifact: {name}")
        result[name] = digest(path)
    return result


def verify(output):
    manifest = json.loads((output / "verification.json").read_text(encoding="utf-8"))
    if manifest["sha256"] != hashes(output / "artifacts"):
        raise ValueError("Build artifacts do not match the verification record")


def build(output, offline):
    src = output / "src"
    target = output / "cargo"
    artifacts = output / "artifacts"
    output.mkdir(parents=True)
    manifest = snapshot(src)
    artifacts.mkdir()
    flutter = shutil.which("flutter")
    npm = shutil.which("npm")
    if not flutter or not npm:
        raise ValueError("Flutter and npm must be on PATH")
    if version("wasm-bindgen", "--version") != "wasm-bindgen 0.2.130":
        raise ValueError("Expected wasm-bindgen 0.2.130")
    compiler = os.environ.get("CC_wasm32_unknown_unknown") or shutil.which("clang")
    if not compiler:
        raise ValueError("Provide clang on PATH or set CC_wasm32_unknown_unknown")
    rustc = version("rustc", "-vV")
    host = next(line.split(": ")[1] for line in rustc.splitlines() if line.startswith("host: "))
    sdk = json.loads(version(flutter, "--no-version-check", "--version", "--machine"))
    manifest.update(
        profile="release",
        native={"target": host, "features": ["default", "webrtc"]},
        web={"target": "wasm32-unknown-unknown", "session_features": ["browser"]},
        tools={"rustc": rustc.splitlines()[0], "cargo": version("cargo", "--version"),
               "node": version("node", "--version"), "npm": version(npm, "--version"),
               "wasm_bindgen": version("wasm-bindgen", "--version"),
               "wasm_cc": version(compiler, "--version").splitlines()[0],
               "flutter": sdk["frameworkVersion"], "dart": sdk["dartSdkVersion"]},
    )
    env = {**os.environ, "CARGO_TARGET_DIR": str(target)}
    env.pop("CARGO_BUILD_TARGET", None)

    def run(*args, cwd=src):
        subprocess.run(args, cwd=cwd, env=env, check=True)

    locked = ["--offline"] if offline else []
    cargo = ["cargo", "build", "--release", "--locked", *locked]
    run(*cargo, "-p", "nexdesk-agent", "-p", "nexdesk-ffi")
    agent, library = components()
    for name in (agent, library):
        shutil.copy2(target / "release" / name, artifacts / name)
    web = src / "apps/web"
    run(*cargo, "--target", "wasm32-unknown-unknown", "-p", "nexdesk-browser-core")
    run("wasm-bindgen", "--target", "web", "--out-dir", web / "public/core", "--out-name",
        "nexdesk_core", target / "wasm32-unknown-unknown/release/nexdesk_browser_core.wasm")
    for name in WEB:
        shutil.copy2(web / "public/core" / name, artifacts / name)
    for site in SITES:
        directory = src / "apps" / site
        run(npm, "ci", "--no-audit", "--no-fund", *locked, cwd=directory)
        run(npm, "run", "build", cwd=directory)
        run(npm, "test", cwd=directory)
        shutil.copytree(directory / "dist", artifacts / site, symlinks=True)
    run("node", "tools/contracts/check.mjs")

    desktop = src / "apps/desktop"
    run(flutter, "--no-version-check", "pub", "get", "--enforce-lockfile", *locked, cwd=desktop)
    run(artifacts / agent, "--version")
    env.update(NEXDESK_REQUIRE_NATIVE_TEST="1", NEXDESK_FILE_PANEL_TEST_AGENT=str(artifacts / agent))
    tests = ["../../tools/contracts/ffi_test.dart", "test/file_panel_acceptance_test.dart"]
    for index, test in enumerate(tests):
        profile = output / f"profile-{index}"
        profile.mkdir()
        env["NEXDESK_DATA_DIR"] = str(profile)
        run(flutter, "test", "--no-pub", "-r", "expanded",
            f"--dart-define=NEXDESK_CORE_LIBRARY={artifacts / library}",
            "--dart-define=NEXDESK_TEST_ACCESS_REVIEW=true", test, cwd=desktop)
    manifest["sha256"] = hashes(artifacts)
    (output / "verification.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline="\n")
    verify(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    if args.verify_only:
        verify(args.output.resolve())
    else:
        build(args.output.resolve(), args.offline)
