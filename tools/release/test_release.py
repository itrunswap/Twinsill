import configparser
import importlib.util
import json
import os
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import zipfile
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

if __package__:
    from . import android_signing, build_record, checksums, notices, portable
else:
    import android_signing
    import build_record
    import checksums
    import notices
    import portable


def cli(script, *args, success=True):
    result = subprocess.run(
        (sys.executable, "-X", "utf8", Path(__file__).with_name(script), *args),
        capture_output=True, encoding="utf-8", timeout=20,
    )
    if (result.returncode == 0) != success:
        raise AssertionError(result.stderr or result.stdout or result.returncode)


class BuildRecordTest(unittest.TestCase):
    def test_source_digest_covers_paths_and_contents_in_stable_order(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ("a", "b", "c"):
                (root / name).write_bytes(b"input")
            digest = build_record.source_digest(root, ["a", "b"])
            self.assertEqual(digest, build_record.source_digest(root, ["b", "a"]))
            self.assertNotEqual(digest, build_record.source_digest(root, ["a", "c"]))
            (root / "a").write_bytes(b"changed")
            self.assertNotEqual(digest, build_record.source_digest(root, ["a", "b"]))

    def test_artifact_verification_rejects_mixed_missing_and_empty_files(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            artifacts = root / "artifacts"
            artifacts.mkdir()
            for name in (*build_record.components(), *build_record.WEB):
                (artifacts / name).write_bytes(name.encode())
            record = {"sha256": build_record.hashes(artifacts)}
            (root / "verification.json").write_text(json.dumps(record), encoding="utf-8")
            build_record.verify(root)
            for name in record["sha256"]:
                path = artifacts / name
                for payload in (b"other build", b""):
                    path.write_bytes(payload)
                    with self.assertRaises(ValueError):
                        build_record.verify(root)
                path.unlink()
                with self.assertRaises(ValueError):
                    build_record.verify(root)
                path.write_bytes(name.encode())

    def test_existing_output_is_never_reused(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(FileExistsError):
                build_record.build(Path(folder), offline=True)


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="nexdesk-release-test-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)

    def test_notices_include_vendored_crates_and_exclude_workspace_packages(self):
        packages = [
            {"name": name, "version": "1", "source": None, "license": "Apache-2.0",
             "license_file": None, "manifest_path": str(notices.ROOT / "crates" / path / "Cargo.toml")}
            for name, path in (("libwebrtc", "vendor/libwebrtc"), ("turn", "vendor/turn"),
                               ("nexdesk-core", "nexdesk-core"))
        ]
        with patch.object(notices.subprocess, "check_output", return_value=json.dumps({"packages": packages})):
            entries = {label: files for label, _, files in notices.cargo("aarch64-apple-darwin")}
        self.assertEqual(set(entries), {"Rust libwebrtc 1", "Rust turn 1"})
        for files in entries.values():
            self.assertIn("LICENSE-APACHE", {path.name for path in files})

    def test_windows_bundle_contains_read_only_service_diagnostics_and_license(self):
        script = Path(__file__).with_name("package-desktop.py")
        spec = importlib.util.spec_from_file_location("desktop_package", script)
        desktop = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {"notices": notices}):
            spec.loader.exec_module(desktop)
        desktop.ROOT = self.root
        manifest = self.root / "apps/desktop/pubspec.yaml"
        manifest.parent.mkdir(parents=True)
        manifest.write_text("version: 1.0.3+20\n", encoding="utf-8")
        bundle = self.root / "bundle"
        (bundle / "data").mkdir(parents=True)
        for name in ("twinsill_desktop.exe", "twinsill-agent.exe", "twinsill-cli.exe",
                     "nexdesk_ffi.dll", "flutter_windows.dll", "msvcp140.dll",
                     "vcruntime140.dll", "vcruntime140_1.dll"):
            (bundle / name).touch()
        with patch.object(desktop.sys, "platform", "win32"), patch.object(desktop.subprocess, "run") as run:
            with self.assertRaises(FileNotFoundError):
                desktop.package(bundle, bundle, bundle)
            (bundle / "twinsill-service.exe").write_bytes(b"diagnostics")
            output = desktop.package(bundle, bundle, bundle)
        with zipfile.ZipFile(output) as archive:
            self.assertEqual(archive.read("twinsill-service.exe"), b"diagnostics")
        command = run.call_args.args[0]
        self.assertEqual(command[-3:], [
            "--extra", "twinsill-service.exe (nexdesk-service, Apache-2.0)",
            str(self.root / "LICENSE"),
        ])
        inventory = self.root / "NOTICES.txt"
        cli("notices.py", inventory, "--extra", command[-2], notices.ROOT / "LICENSE")
        text = inventory.read_text(encoding="utf-8")
        self.assertIn("twinsill-service.exe", text)
        self.assertIn("Apache License", text)

    def test_mac_launch_agent_runs_the_gui_in_aqua_and_respects_clean_exit(self):
        label = "dev.nexdesk.twinsill.agent"
        path = notices.ROOT / "deploy/service" / f"{label}.plist"
        job = plistlib.loads(path.read_bytes())
        self.assertEqual(job["Label"], label)
        self.assertEqual(job["LimitLoadToSessionType"], "Aqua")
        self.assertEqual(job["ProcessType"], "Interactive")
        self.assertIs(job["RunAtLoad"], True)
        self.assertEqual(job["KeepAlive"], {"SuccessfulExit": False})
        self.assertEqual(job["ProgramArguments"], ["/Applications/Twinsill.app/Contents/MacOS/Twinsill"])
        for key in ("StandardOutPath", "StandardErrorPath"):
            self.assertTrue(job[key].startswith("~/Library/Logs/Twinsill/"))

    def test_mac_install_is_limited_to_the_logged_in_user(self):
        script = (notices.ROOT / "deploy/service/install-macos-agent.sh").read_text(encoding="utf-8")
        self.assertIn("set -euo pipefail", script)
        self.assertIn('$(uname -s)', script)
        self.assertIn('uid="$(id -u)"', script)
        self.assertRegex(script, r'if \[\[ "\$uid" == 0 \]\]; then[^\n]*\n[^\n]+\n\s+exit 1')
        self.assertIn('domain="gui/$uid"', script)
        self.assertIn('launchctl bootstrap "$domain" "$installed"', script)
        self.assertIn('launchctl bootout "$domain/$label"', script)
        self.assertIn('launchctl print "$domain/$label"', script)
        self.assertIn('$HOME/Library/LaunchAgents', script)
        self.assertIn('$HOME/Library/Logs/Twinsill', script)
        self.assertNotIn("/Library/LaunchDaemons", script)

    def test_linux_user_service_is_bound_to_the_graphical_session(self):
        path = notices.ROOT / "deploy/service/twinsill-agent.service"
        unit = configparser.ConfigParser(interpolation=None)
        unit.read_string(path.read_text(encoding="utf-8"))
        self.assertEqual(unit["Unit"]["PartOf"], "graphical-session.target")
        self.assertEqual(unit["Unit"]["After"].split(), ["graphical-session.target", "network-online.target"])
        self.assertEqual(unit["Install"]["WantedBy"], "graphical-session.target")
        service = unit["Service"]
        self.assertEqual(service["Type"], "simple")
        self.assertEqual(service["ExecStart"], "/opt/twinsill/twinsill_desktop")
        self.assertEqual(service["Restart"], "on-failure")
        self.assertEqual(service["RestartSec"], "3s")
        self.assertTrue(service.getboolean("NoNewPrivileges"))
        self.assertNotIn("User", service)

    def test_windows_installer_keeps_user_scope_as_default(self):
        setup = Path(__file__).with_name("windows-setup.iss").read_text(encoding="utf-8")
        self.assertIn("PrivilegesRequired=lowest", setup.splitlines())
        self.assertIn("PrivilegesRequiredOverridesAllowed=dialog", setup.splitlines())
        self.assertIn(r"DefaultDirName={autopf}\Twinsill", setup.splitlines())
        self.assertNotIn("installservice", setup.lower())

    def test_android_signing_restores_configured_key_and_escapes_properties(self):
        env = {
            "ANDROID_KEYSTORE_BASE64": "dGVz\ndA==",
            "ANDROID_KEYSTORE_PASSWORD": " store\\pass",
            "ANDROID_KEY_ALIAS": "邻窗",
            "ANDROID_KEY_PASSWORD": "key=pass",
            "GITHUB_REF": "refs/tags/v1.0.3",
        }
        android_signing.prepare(self.root, env)
        self.assertEqual((self.root / "twinsill.jks").read_bytes(), b"test")
        config = (self.root / "signing.properties").read_text(encoding="ascii")
        self.assertIn(r"storePassword=\ store\\pass", config)
        self.assertIn(r"keyAlias=\u90bb\u7a97", config)
        self.assertIn("keyPassword=key=pass", config)

    def test_malformed_android_keystore_is_never_replaced_with_a_preview_key(self):
        env = {
            "PREVIEW_ONLY": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/test", "ANDROID_KEYSTORE_BASE64": "%%%",
            "ANDROID_KEY_ALIAS": "test", "ANDROID_KEYSTORE_PASSWORD": "test",
            "ANDROID_KEY_PASSWORD": "test",
        }
        with self.assertRaisesRegex(ValueError, "Invalid ANDROID_KEYSTORE_BASE64"):
            android_signing.prepare(self.root, env)
        self.assertFalse(any(self.root.iterdir()))

    def test_only_explicit_branch_previews_can_fall_back_to_an_ephemeral_key(self):
        preview = {"PREVIEW_ONLY": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
                   "GITHUB_REF": "refs/heads/test"}
        for change in ({"GITHUB_REF": "refs/tags/v1.0.3"}, {"GITHUB_EVENT_NAME": "push"},
                       {"PREVIEW_ONLY": "false"}, {"ANDROID_KEY_ALIAS": "incomplete"},
                       {"ANDROID_KEYSTORE_BASE64": "not a key"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                android_signing.prepare(self.root, preview | change)
        with patch.object(android_signing.subprocess, "run") as keytool, patch("builtins.print") as warn:
            android_signing.prepare(self.root, preview)
            keytool.assert_called_once()
            self.assertIn("::warning::", warn.call_args.args[0])
            self.assertIn("-storepass:env", keytool.call_args.args[0])

    def test_release_checksums_cover_all_packages_and_partial_rebuilds(self):
        incoming = self.root / "incoming"
        previous = self.root / "previous"
        dist = self.root / "dist"
        incoming.mkdir()
        prefix = "Twinsill-1.0.3-"
        for name in checksums.ALL:
            path = incoming / (prefix + name)
            path.write_bytes(name.encode())
            if "macOS" in name and name.endswith(".zip"):
                (incoming / (path.name + ".sha256")).write_text(
                    f"{checksums.digest(path)}  {path.name}\n", encoding="ascii")
        checksums.collect("v1.0.3", "all", incoming, previous, dist)
        manifest = (dist / "SHA256SUMS.txt").read_text(encoding="ascii").splitlines()
        self.assertEqual(len(manifest), 14)
        self.assertEqual(manifest, [
            f"{checksums.digest(dist / (prefix + name))}  {prefix}{name}" for name in sorted(checksums.ALL)
        ])
        dist.rename(previous)
        rebuild = self.root / "linux"
        rebuild.mkdir()
        for name in checksums.PACKAGES["linux"]:
            (rebuild / (prefix + name)).write_bytes(b"updated")
        checksums.collect("v1.0.3", "linux", rebuild, previous, dist)
        updated = (dist / "SHA256SUMS.txt").read_text(encoding="ascii").splitlines()
        self.assertEqual(len(updated), 14)
        self.assertEqual(len(set(updated) - set(manifest)), 3)
        self.assertEqual(len(list(dist.iterdir())), 4)
        broken = incoming / (prefix + "Desktop-macOS-arm64.zip")
        broken.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "Invalid macOS checksum"):
            checksums.collect("v1.0.3", "all", incoming, previous, self.root / "bad")
        broken.unlink()
        with self.assertRaisesRegex(ValueError, "Missing release assets"):
            checksums.collect("v1.0.3", "all", incoming, previous, self.root / "bad")

    def test_two_signed_releases_reject_tampering_and_roll_back(self):
        private = self.root / "private.pem"
        public = self.root / "public.pem"
        portable.openssl("genpkey", "-algorithm", "ED25519", "-out", private)
        portable.openssl("pkey", "-in", private, "-pubout", "-out", public)
        payload = self.root / "payload"
        root = self.root / "installed"
        payload.mkdir()
        for revision in (1, 2):
            (payload / "runner").write_text(f"release-{revision}", encoding="utf-8")
            bundle = self.root / f"release-{revision}.zip"
            cli(
                "portable.py", "package", payload, bundle, "--version", f"1.0.{revision}",
                "--target", portable.current_target(), "--entrypoint", "runner", "--protocol", "1",
                "--key", private,
            )
            cli("portable.py", "verify", bundle, "--key", public)
            cli("portable.py", "install", root, bundle, "--key", public)
        with closing(sqlite3.connect(root / "activation.sqlite3")) as db:
            current, previous = db.execute("SELECT current,previous FROM active").fetchone()
        (root / "versions" / current / "payload" / "runner").write_text("tampered!", encoding="utf-8")
        cli("portable.py", "launch", root, "--key", public, success=False)
        corrupt = self.root / "corrupt.zip"
        with zipfile.ZipFile(bundle) as original, zipfile.ZipFile(corrupt, "w") as modified:
            for name in original.namelist():
                modified.writestr(name, b"tampered!" if name == "payload/runner" else original.read(name))
        cli("portable.py", "install", root, corrupt, "--key", public, success=False)
        cli("portable.py", "rollback", root, "--key", public)
        restored = portable.installed(root.resolve(), previous, public)
        self.assertEqual(restored.read_text(encoding="utf-8"), "release-1")
        cli("portable.py", "rollback", root, "--key", public, success=False)

    def test_snapshot_and_restore_does_not_resurrect_revoked_devices(self):
        primary = self.root / "directory.sqlite"
        checkpoint = self.root / "snapshot.sqlite"
        before = self.root / "before.sqlite"
        with closing(sqlite3.connect(primary)) as running:
            running.executescript(
                """PRAGMA journal_mode=WAL;
                CREATE TABLE device (id TEXT PRIMARY KEY, registration_key TEXT, fingerprint TEXT, revoked INT);
                INSERT INTO device VALUES ('device1', 'registered-1', 'key-1', 0);
                """
            )
            cli("database.py", "backup", primary, checkpoint, "--kind", "directory")
            cli("database.py", "backup", primary, checkpoint, "--kind", "directory", success=False)
            running.execute("UPDATE device SET revoked=1")
            running.execute("INSERT INTO device VALUES ('device2', 'registered-2', 'key-2', 1)")
            running.execute("INSERT INTO device VALUES ('device3', 'registered-3', 'key-3', 0)")
            running.commit()
        cli("database.py", "restore", checkpoint, primary, "--kind", "directory", "--stopped", "--before", before)
        with closing(sqlite3.connect(primary)) as db:
            self.assertEqual(db.execute("SELECT id,revoked FROM device ORDER BY id").fetchall(), [
                ("device1", 1), ("device2", 1),
            ])
        with closing(sqlite3.connect(before)) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM device").fetchone(), (3,))

    def test_desktop_restore_from_old_profile_clears_unattended_approvals(self):
        primary = self.root / "desktop.sqlite3"
        restored = self.root / "restored.sqlite3"
        with closing(sqlite3.connect(primary)) as db:
            db.executescript(
                """CREATE TABLE lan_recent (id TEXT);
                INSERT INTO lan_recent VALUES ('previous-connection');
                CREATE TABLE lan_listener (port INT);
                INSERT INTO lan_listener VALUES (53980);
                CREATE TABLE desktop_access_policy (unattended INT);
                INSERT INTO desktop_access_policy VALUES (1);
                CREATE TABLE trusted_controller (id TEXT);
                INSERT INTO trusted_controller VALUES ('old-approval');
                """
            )
        cli("database.py", "restore", primary, restored, "--kind", "desktop", "--stopped")
        self.assertTrue(os.path.isfile(restored))
        with closing(sqlite3.connect(restored)) as db:
            self.assertEqual(db.execute("SELECT port FROM lan_listener").fetchone(), (53980,))
            self.assertEqual(db.execute("SELECT unattended FROM desktop_access_policy").fetchone(), (0,))
            self.assertEqual(db.execute("SELECT count(*) FROM trusted_controller").fetchone(), (0,))


if __name__ == "__main__":
    unittest.main()
