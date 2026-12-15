"""Build and check native Linux/macOS installers from an unpacked desktop release."""

import argparse
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def macos(app, version, work, destination):
    arch = {"arm64": "arm64", "x86_64": "x64"}[platform.machine()]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info["CFBundleShortVersionString"] != version or app.name != "Twinsill.app":
        raise ValueError("unexpected macOS release bundle")
    run("codesign", "--verify", "--deep", "--strict", app)
    payload = work / "root"
    payload.mkdir()
    run("ditto", app, payload / app.name)
    components = work / "components.plist"
    run("pkgbuild", "--analyze", "--root", payload, components)
    # An old copy may still be in Downloads or Trash. Always install in
    # /Applications and replace the complete app, including its managed agent.
    bundles = plistlib.loads(components.read_bytes())
    if not any(Path(item["RootRelativeBundlePath"]) == Path(app.name) for item in bundles):
        raise ValueError("pkgbuild did not recognize Twinsill.app")
    for item in bundles:
        item["BundleIsRelocatable"] = False
        item["BundleOverwriteAction"] = "upgrade"
    components.write_bytes(plistlib.dumps(bundles))
    package = work / f"Twinsill-{version}-Desktop-macOS-{arch}.pkg"
    run("pkgbuild", "--root", payload, "--component-plist", components,
        "--identifier", info["CFBundleIdentifier"] + ".pkg", "--version", version,
        "--install-location", "/Applications", package)
    expanded = work / "expanded"
    run("pkgutil", "--expand-full", package, expanded)
    installed = expanded / "Payload" / app.name
    run("codesign", "--verify", "--deep", "--strict", installed)
    run("diff", "-qr", app, installed)
    run(installed / "Contents/MacOS/twinsill-cli", "check-id", "012345678")
    package.replace(destination / package.name)


def linux(bundle, version, work, destination):
    if platform.machine() != "x86_64":
        raise ValueError("the Linux package requires an x64 build")
    payload = work / "root"
    app = payload / "opt/twinsill"
    shutil.copytree(bundle, app, symlinks=True)
    for name in ("twinsill_desktop", "twinsill-agent", "twinsill-cli"):
        (app / name).chmod(0o755)
    desktop = payload / "usr/share/applications/twinsill.desktop"
    desktop.parent.mkdir(parents=True)
    desktop.write_text(
        "[Desktop Entry]\nType=Application\nName=Twinsill\nName[zh_CN]=邻窗 Twinsill\n"
        "Exec=/opt/twinsill/twinsill_desktop\nIcon=twinsill\nTerminal=false\n"
        "Categories=Network;RemoteAccess;\n",
        encoding="utf-8",
    )
    icon = payload / "usr/share/icons/hicolor/scalable/apps/twinsill.svg"
    icon.parent.mkdir(parents=True)
    shutil.copyfile(ROOT / "apps/web/public/twinsill.svg", icon)
    commands = payload / "usr/bin"
    commands.mkdir(parents=True)
    (commands / "twinsill").symlink_to("/opt/twinsill/twinsill_desktop")
    (commands / "twinsill-cli").symlink_to("/opt/twinsill/twinsill-cli")

    # Derive system library versions from the binaries of this exact build.
    # Flutter and the Rust core ship privately in the application directory.
    debian = work / "debian"
    debian.mkdir()
    (debian / "control").write_text("Source: twinsill\n", encoding="utf-8")
    binaries = [app / name for name in ("twinsill_desktop", "twinsill-agent", "twinsill-cli",
                                        "libnexdesk_ffi.so", "lib/libflutter_linux_gtk.so")]
    dependencies = subprocess.check_output(
        ["dpkg-shlibdeps", "-O", "--ignore-missing-info", f"-l{app / 'lib'}", *binaries],
        cwd=work, text=True,
    )
    depends = next(line.split("=", 1)[1] for line in dependencies.splitlines()
                   if line.startswith("shlibs:Depends="))
    if "libgtk-3" not in depends or "libc6" not in depends:
        raise ValueError("incomplete Debian dependency list")
    control = payload / "DEBIAN/control"
    control.parent.mkdir(mode=0o755)
    control.write_text(
        f"Package: twinsill\nVersion: {version}\nArchitecture: amd64\n"
        "Section: net\nPriority: optional\n"
        "Maintainer: Twinsill contributors <itrunswap@users.noreply.github.com>\n"
        f"Depends: {depends}\n"
        "Homepage: https://github.com/itrunswap/Twinsill\n"
        "Description: Twinsill remote desktop and file transfer client\n",
        encoding="utf-8",
    )
    package = work / f"Twinsill-{version}-Desktop-Linux-x64.deb"
    run("dpkg-deb", "--build", "--root-owner-group", payload, package)
    run("dpkg-deb", "--info", package)
    expanded = work / "expanded"
    run("dpkg-deb", "--extract", package, expanded)
    installed = expanded / "opt/twinsill"
    run("diff", "-qr", bundle, installed)
    run(installed / "twinsill-cli", "check-id", "012345678")
    package.replace(destination / package.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="extracted Linux directory or macOS .app")
    parser.add_argument("version", help="release version without the v prefix")
    args = parser.parse_args()
    if not re.fullmatch(r"\d+\.\d+\.\d+", args.version):
        parser.error("invalid version")
    builders = {"linux": linux, "darwin": macos}
    if sys.platform not in builders:
        parser.error("Windows uses windows-setup.iss")
    output = ROOT / "target" / f"release-{args.version}"
    output.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=output) as scratch:
        builders[sys.platform](args.bundle.resolve(), args.version, Path(scratch), output)
