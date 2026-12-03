#!/usr/bin/env python3
"""Unit and smoke tests for tools/build_daemon_bundle.py."""
from __future__ import annotations

import importlib.util
import os
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "build_daemon_bundle.py"
SPEC = importlib.util.spec_from_file_location("build_daemon_bundle", MODULE_PATH)
assert SPEC and SPEC.loader
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class BuildDaemonBundleTests(unittest.TestCase):
    def test_canonical_bundle_names(self) -> None:
        self.assertEqual(
            mod.canonical_bundle_names("1.0.0"),
            (
                "kiteon-daemon-1.0.0-portable.zip",
                "kiteon-daemon-1.0.0-portable.tar.gz",
            ),
        )
        self.assertEqual(
            mod.canonical_win_standalone_name("1.0.0"),
            "kiteon-daemon-1.0.0-win-x64.zip",
        )

    def test_scan_archive_flags_forbidden_and_traversal_entries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bad_zip = Path(tmp) / "bad.zip"
            with zipfile.ZipFile(bad_zip, "w") as zf:
                zf.writestr("kiteon-daemon-1.0.0/bin/kiteon-daemon.mjs", "ok")
                zf.writestr("kiteon-daemon-1.0.0/node_modules/@kiteon/daemon/dist/test/x.js", "bad")
                zf.writestr("kiteon-daemon-1.0.0/node_modules/typescript/lib/tsc.js", "bad")
                zf.writestr("../escape.txt", "bad")
            issues = mod.scan_archive_entries(bad_zip)
            self.assertTrue(any("dist/test" in i for i in issues))
            self.assertTrue(any("typescript" in i for i in issues))
            self.assertTrue(any("traversal" in i for i in issues))

    def test_build_and_smoke_verify_real_portable_bundle(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent
        semver = mod.read_root_version(repo_root)
        with tempfile.TemporaryDirectory(prefix="kiteon-bundle-test-") as tmp:
            out_dir = Path(tmp)
            # Pre-seed an APK SHA256SUMS entry to verify clean merging
            fake_apk_hash = "a" * 64
            (out_dir / "SHA256SUMS").write_text(
                f"{fake_apk_hash}  kiteon-{semver}-arm64-v8a.apk\n",
                encoding="utf-8",
            )
            zip_path, tar_path = mod.build_daemon_bundles(
                repo_root, out_dir, semver, skip_build=True
            )
            self.assertTrue(zip_path.is_file())
            self.assertTrue(tar_path.is_file())

            # Rebuilding into another directory produces identical deterministic hashes
            out_dir2 = out_dir / "second"
            zip_path2, tar_path2 = mod.build_daemon_bundles(
                repo_root, out_dir2, semver, skip_build=True
            )
            self.assertEqual(mod.sha256_file(zip_path), mod.sha256_file(zip_path2))
            self.assertEqual(mod.sha256_file(tar_path), mod.sha256_file(tar_path2))

            # Verify executable bits in tar.gz for POSIX launchers and standalone relay Docker config
            with tarfile.open(tar_path, "r:gz") as tf:
                by_name = {m.name: m for m in tf.getmembers()}
                sh_member = by_name[f"kiteon-daemon-{semver}/start-kiteon-daemon.sh"]
                cmd_member = by_name[f"kiteon-daemon-{semver}/start-kiteon-daemon.command"]
                self.assertEqual(sh_member.mode & 0o777, 0o755)
                self.assertEqual(cmd_member.mode & 0o777, 0o755)
                compose_f = tf.extractfile(f"kiteon-daemon-{semver}/relay/docker-compose.yml")
                assert compose_f is not None
                compose_txt = compose_f.read().decode("utf-8")
                self.assertIn("context: .", compose_txt)
                self.assertNotIn("context: ../..", compose_txt)
                self.assertIn(f"kiteon-daemon-{semver}/relay/node_modules/ws/package.json", by_name)

            # Full verification including live Node extract smoke test + combined SHA256SUMS merge
            entries = mod.verify_daemon_bundle_dir(
                out_dir,
                semver,
                run_smoke=True,
                update_combined_sha256sums=True,
            )
            self.assertEqual(len(entries), 2)
            combined = (out_dir / "SHA256SUMS").read_text(encoding="utf-8")
            self.assertIn(f"kiteon-{semver}-arm64-v8a.apk", combined)
            self.assertIn(f"kiteon-daemon-{semver}-portable.zip", combined)
            self.assertIn(f"kiteon-daemon-{semver}-portable.tar.gz", combined)

    def test_build_and_smoke_verify_win_standalone_bundle(self) -> None:
        if os.name != "nt":
            self.skipTest("Local Windows node.exe runtime test runs on Windows hosts")
        repo_root = Path(__file__).resolve().parent.parent
        semver = mod.read_root_version(repo_root)
        with tempfile.TemporaryDirectory(prefix="kiteon-win-standalone-test-") as tmp:
            out_dir = Path(tmp)
            mod.build_daemon_bundles(repo_root, out_dir, semver, skip_build=True)
            win_zip = mod.build_win_standalone_bundle(
                repo_root, out_dir, semver, skip_build=True
            )
            self.assertTrue(win_zip.is_file())

            # Verify deterministic hash across rebuilds
            out_dir2 = out_dir / "second"
            win_zip2 = mod.build_win_standalone_bundle(
                repo_root, out_dir2, semver, skip_build=True
            )
            self.assertEqual(mod.sha256_file(win_zip), mod.sha256_file(win_zip2))

            # Verify clean root layout & embedded MIT Node LICENSE inside archive
            with zipfile.ZipFile(win_zip, "r") as zf:
                names = set(zf.namelist())
                prefix = f"kiteon-{semver}-win-x64/"
                top_level = {
                    n[len(prefix):].split("/", 1)[0]
                    for n in names
                    if n.startswith(prefix)
                }
                self.assertEqual(top_level, {"Start Kiteon.bat", "README.txt", "app"})
                self.assertIn(f"{prefix}app/runtime/node/node.exe", names)
                self.assertIn(f"{prefix}app/runtime/node/LICENSE", names)
                self.assertIn(f"{prefix}app/bin/launch-hidden.ps1", names)
                bat_txt = zf.read(f"{prefix}Start Kiteon.bat").decode("utf-8")
                self.assertIn("launch-hidden.ps1", bat_txt)
                self.assertIn(":foreground_run", bat_txt)

            # Verify full zero-PATH smoke test & SHA256SUMS inclusion
            entries = mod.verify_daemon_bundle_dir(
                out_dir,
                semver,
                run_smoke=True,
                update_combined_sha256sums=True,
            )
            self.assertEqual(len(entries), 3)
            combined = (out_dir / "SHA256SUMS").read_text(encoding="utf-8")
            self.assertIn(f"kiteon-daemon-{semver}-win-x64.zip", combined)


if __name__ == "__main__":
    unittest.main()
