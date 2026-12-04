import importlib.util
import pathlib
import sys
import tempfile
import unittest
import zipfile

_MOD_PATH = pathlib.Path(__file__).resolve().parent / "build_release_apks.py"
_SPEC = importlib.util.spec_from_file_location("build_release_apks", _MOD_PATH)
assert _SPEC and _SPEC.loader
rel_tool = importlib.util.module_from_spec(_SPEC)
sys.modules["build_release_apks"] = rel_tool
_SPEC.loader.exec_module(rel_tool)


class BuildReleaseApksTests(unittest.TestCase):
    def test_reads_semver_and_build_number(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pub = pathlib.Path(tmp) / "pubspec.yaml"
            pub.write_text("name: kiteon_mobile\nversion: 1.0.0+2026120201\n", encoding="utf-8")
            self.assertEqual(rel_tool.read_mobile_version(pub), ("1.0.0", "2026120201"))

    def test_parses_apksigner_sha256_digest(self) -> None:
        sample = (
            "Signer #1 certificate DN: CN=Kiteon\n"
            "Signer #1 certificate SHA-256 digest: A1B2C3D4" + ("0" * 56) + "\n"
            "Signer #1 certificate SHA-1 digest: deadbeef\n"
        )
        self.assertEqual(
            rel_tool.parse_apksigner_sha256(sample),
            "a1b2c3d4" + ("0" * 56),
        )
        # Android build-tools 37+ V2 Signer format (ignoring SourceStamp & public key lines)
        bt37 = (
            "Verifies\n"
            "V2 Signer: certificate DN: CN=Kiteon, O=Kiteon Open Source, C=US\n"
            "V2 Signer: certificate SHA-256 digest: B1C2D3E4" + ("f" * 56) + "\n"
            "V2 Signer: public key SHA-256 digest: " + ("9" * 64) + "\n"
            "SourceStamp certificate SHA-256 digest: " + ("8" * 64) + "\n"
        )
        self.assertEqual(
            rel_tool.parse_apksigner_sha256(bt37),
            "b1c2d3e4" + ("f" * 56),
        )
        # Build-tools 37+ multi-signer / hybrid scheme without `#2` must be rejected
        bt37_multi = (
            "Verifies\n"
            "V2 Signer: certificate SHA-256 digest: " + ("a" * 64) + "\n"
            "V3.2 Signer: certificate SHA-256 digest: " + ("b" * 64) + "\n"
        )
        self.assertEqual(len(rel_tool.extract_apksigner_cert_digests(bt37_multi)), 2)
        self.assertIsNone(rel_tool.parse_apksigner_sha256(bt37_multi))
        self.assertIsNone(rel_tool.parse_apksigner_sha256("DOES NOT VERIFY"))

    def test_rejects_debug_and_multi_signer_cert_output(self) -> None:
        debug_out = (
            "Signer #1 certificate DN: C=US, O=Android, CN=Android Debug\n"
            "Signer #1 certificate SHA-256 digest: " + ("a" * 64) + "\n"
        )
        self.assertIsNotNone(rel_tool.DEBUG_CERT_DN_RE.search(debug_out))
        multi_out = (
            "Signer #1 certificate DN: CN=Kiteon\n"
            "Signer #1 certificate SHA-256 digest: " + ("a" * 64) + "\n"
            "Signer #2 certificate DN: CN=Other\n"
        )
        self.assertIsNotNone(rel_tool.MULTI_SIGNER_RE.search(multi_out))

    def test_check_key_properties_fails_closed_when_missing_or_incomplete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mobile_dir = pathlib.Path(tmp)
            with self.assertRaises(FileNotFoundError):
                rel_tool.check_key_properties(mobile_dir)

            kp = mobile_dir / "android" / "key.properties"
            kp.parent.mkdir(parents=True)
            kp.write_text("storeFile=release.jks\nkeyAlias=kiteon\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                rel_tool.check_key_properties(mobile_dir)

            # Missing keystore file on disk must fail
            kp.write_text(
                "storeFile=release.jks\nstorePassword=<test-store-pass>\nkeyAlias=kiteon\nkeyPassword=<test-key-pass>\n",
                encoding="utf-8",
            )
            with self.assertRaises(FileNotFoundError):
                rel_tool.check_key_properties(mobile_dir)

            # Unescaped single backslash in Windows path must fail
            kp.write_text(
                "storeFile=keys\\release.jks\nstorePassword=<test-store-pass>\nkeyAlias=kiteon\nkeyPassword=<test-key-pass>\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                rel_tool.check_key_properties(mobile_dir)

            # Existing keystore resolved relative to apps/mobile/android/app/ passes
            app_dir = mobile_dir / "android" / "app"
            app_dir.mkdir(parents=True)
            (app_dir / "release.jks").write_bytes(b"fake-keystore")
            kp.write_text(
                "storeFile=release.jks\nstorePassword=<test-store-pass>\nkeyAlias=kiteon\nkeyPassword=<test-key-pass>\n",
                encoding="utf-8",
            )
            self.assertEqual(rel_tool.check_key_properties(mobile_dir), kp)

    def test_scan_apk_forbidden_entries_and_verify_release_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp)
            for abi in rel_tool.TARGET_ABIS:
                apk = out / rel_tool.canonical_apk_name("1.0.0", abi)
                with zipfile.ZipFile(apk, "w") as zf:
                    zf.writestr("AndroidManifest.xml", b"ok")
                    zf.writestr("classes.dex", b"ok")

            # Pre-seed a real current-semver daemon bundle plus stale/missing entries to verify pruning
            (out / "kiteon-daemon-1.0.0-portable.zip").write_bytes(b"bundle")
            fake_bundle_hash = "b" * 64
            (out / "SHA256SUMS").write_text(
                f"{fake_bundle_hash}  kiteon-daemon-1.0.0-portable.zip\n"
                + ("d" * 64)
                + "  kiteon-daemon-0.9.0-portable.zip\n"
                + ("e" * 64)
                + "  kiteon-daemon-1.0.0-missing.zip\n"
                + ("c" * 64)
                + "  SHA256SUMS\n"
                + "badhash  stray-file.zip\n",
                encoding="utf-8",
            )
            fake_cert = "a" * 64
            entries, cert = rel_tool.verify_release_dir(
                out,
                "1.0.0",
                "2026120201",
                expected_cert_sha256=fake_cert,
                verify_sig_fn=lambda _p: (True, fake_cert, "ok"),
            )
            self.assertEqual(cert, fake_cert)
            self.assertEqual(len(entries), 3)
            sums = (out / "SHA256SUMS").read_text(encoding="utf-8")
            self.assertIn("kiteon-1.0.0-arm64-v8a.apk", sums)
            self.assertIn(f"{fake_bundle_hash}  kiteon-daemon-1.0.0-portable.zip", sums)
            self.assertNotIn("kiteon-daemon-0.9.0-portable.zip", sums)
            self.assertNotIn("kiteon-daemon-1.0.0-missing.zip", sums)
            self.assertNotIn("  SHA256SUMS\n", sums)
            self.assertNotIn("stray-file.zip", sums)
            md = (out / "RELEASE-CHECKSUMS.md").read_text(encoding="utf-8")
            self.assertIn("`kiteon-1.0.0-x86_64.apk`", md)
            self.assertIn(fake_cert, md)

            # Certificate pin mismatch MUST fail
            with self.assertRaises(RuntimeError):
                rel_tool.verify_release_dir(
                    out,
                    "1.0.0",
                    "2026120201",
                    expected_cert_sha256="b" * 64,
                    verify_sig_fn=lambda _p: (True, fake_cert, "ok"),
                )

            # Inconsistent certificates across split ABIs MUST fail
            certs = iter(["a" * 64, "b" * 64, "a" * 64])
            with self.assertRaises(RuntimeError):
                rel_tool.verify_release_dir(
                    out,
                    "1.0.0",
                    "2026120201",
                    verify_sig_fn=lambda _p: (True, next(certs), "ok"),
                )

            # Injecting a forbidden telemetry/HMS entry MUST fail verification
            bad_apk = out / rel_tool.canonical_apk_name("1.0.0", "arm64-v8a")
            with zipfile.ZipFile(bad_apk, "a") as zf:
                zf.writestr("com/google/mlkit/vision/barcode/Barcode.class", b"bad")
            with self.assertRaises(RuntimeError):
                rel_tool.verify_release_dir(
                    out,
                    "1.0.0",
                    "2026120201",
                    verify_sig_fn=lambda _p: (True, fake_cert, "ok"),
                )

    def test_p2_build_tools_semver_sort_dex_scan_abi_and_unverified_sig_notice(self) -> None:
        from unittest import mock
        import io
        from contextlib import redirect_stdout

        # 1. Numeric build-tools version sorting (37.0.0 > 9.0.0)
        with tempfile.TemporaryDirectory() as tmp:
            sdk = pathlib.Path(tmp) / "sdk"
            for ver in ("9.0.0", "35.0.0", "37.0.0", "38.0.0-rc1"):
                d = sdk / "build-tools" / ver
                d.mkdir(parents=True)
                (d / "apksigner").write_text("", encoding="utf-8")
                (d / "apksigner.bat").write_text("", encoding="utf-8")
            with mock.patch.dict(
                "os.environ",
                {"ANDROID_SDK_ROOT": str(sdk), "HOME": str(tmp), "USERPROFILE": str(tmp)},
                clear=True,
            ), mock.patch("shutil.which", return_value=None):
                picked = rel_tool.find_apksigner()
            assert picked is not None
            self.assertIn("38.0.0-rc1", picked)
            # Confirm 37.0.0 sorts strictly above 9.0.0
            self.assertGreater(
                rel_tool._parse_build_tools_version("37.0.0"),
                rel_tool._parse_build_tools_version("9.0.0"),
            )

        # 2. DEX Dalvik descriptor scan catches GMS / Firebase / HMS inside classes*.dex
        with tempfile.TemporaryDirectory() as tmp:
            dex_apk = pathlib.Path(tmp) / "dex-leak.apk"
            with zipfile.ZipFile(dex_apk, "w") as zf:
                zf.writestr("classes2.dex", b"dex\n035\x00Lcom/google/firebase/analytics/FirebaseAnalytics;\x00")
            hits = rel_tool.scan_apk_forbidden_entries(dex_apk)
            self.assertTrue(any("classes2.dex:Lcom/google/firebase/" in h for h in hits), hits)

        # 3. Mismatched native lib/ ABI check rejects wrong ABI
        with tempfile.TemporaryDirectory() as tmp:
            abi_apk = pathlib.Path(tmp) / "kiteon-1.0.0-arm64-v8a.apk"
            with zipfile.ZipFile(abi_apk, "w") as zf:
                zf.writestr("lib/x86_64/libapp.so", b"elf")
            self.assertIsNotNone(rel_tool.check_apk_abi_libs(abi_apk, "arm64-v8a"))

        # 4. --allow-missing-apksigner prints unverified wording and annotates RELEASE-CHECKSUMS.md
        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp) / "repo"
            (repo / "apps" / "mobile").mkdir(parents=True)
            (repo / "apps" / "mobile" / "pubspec.yaml").write_text("version: 1.0.0+2026120201\n", encoding="utf-8")
            out = pathlib.Path(tmp) / "out"
            out.mkdir()
            for abi in rel_tool.TARGET_ABIS:
                with zipfile.ZipFile(out / rel_tool.canonical_apk_name("1.0.0", abi), "w") as zf:
                    zf.writestr("AndroidManifest.xml", b"ok")
                    zf.writestr(f"lib/{abi}/libapp.so", b"ok")
            buf = io.StringIO()
            with mock.patch.object(rel_tool, "find_apksigner", return_value=None), redirect_stdout(buf):
                rc = rel_tool.main([
                    "--repo-root", str(repo),
                    "--verify-only", str(out),
                    "--allow-missing-apksigner",
                ])
            self.assertEqual(rc, 0)
            self.assertIn("signatures NOT verified", buf.getvalue())
            md = (out / "RELEASE-CHECKSUMS.md").read_text(encoding="utf-8")
            self.assertIn("NOT verified", md)

    def test_verify_release_tag_push_enforces_immutability_parity_and_green_ci(self) -> None:
        import subprocess

        with tempfile.TemporaryDirectory(prefix="kiteon-tag-gate-") as tmp:
            repo = pathlib.Path(tmp) / "repo"
            (repo / "apps" / "mobile").mkdir(parents=True)

            def git(*args: str) -> str:
                p = subprocess.run(
                    ["git", *args],
                    cwd=str(repo),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                return p.stdout.strip()

            git("init")
            git("config", "user.name", "Kiteon Tester")
            git("config", "user.email", "tester@users.noreply.github.com")
            (repo / "package.json").write_text('{"name":"kiteon","version":"1.0.2"}\n', encoding="utf-8")
            (repo / "apps" / "mobile" / "pubspec.yaml").write_text(
                "name: kiteon_mobile\nversion: 1.0.2+2026120501\n", encoding="utf-8"
            )
            (repo / "CHANGELOG.md").write_text("# Changelog\n\n## [1.0.2] - 2026-12-05\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "-m", "chore(repo): bump version to 1.0.2")
            commit_sha = git("rev-parse", "HEAD")

            # Lightweight tag -> rejected
            git("tag", "v1.0.2-light")
            light_sha = git("rev-parse", "v1.0.2-light")
            with self.assertRaisesRegex(RuntimeError, "annotated tag"):
                rel_tool.verify_release_tag_push(
                    repo,
                    "refs/tags/v1.0.2",
                    light_sha,
                    rel_tool.ZERO_GIT_SHA,
                    confirm_release=True,
                    ci_check_fn=lambda _r, _s: (True, "ok"),
                )

            # Annotated tag on matching commit
            git("tag", "-a", "v1.0.2", "-m", "Release v1.0.2")
            tag_sha = git("rev-parse", "v1.0.2")

            # 1. Existing remote tag (move/delete) -> blocked by immutability rule
            with self.assertRaisesRegex(RuntimeError, "immutable"):
                rel_tool.verify_release_tag_push(
                    repo,
                    "refs/tags/v1.0.2",
                    tag_sha,
                    commit_sha,
                    confirm_release=True,
                    ci_check_fn=lambda _r, _s: (True, "ok"),
                )

            # 2. Missing KITEON_CONFIRM_RELEASE=1 -> blocked
            with self.assertRaisesRegex(RuntimeError, "KITEON_CONFIRM_RELEASE=1"):
                rel_tool.verify_release_tag_push(
                    repo,
                    "refs/tags/v1.0.2",
                    tag_sha,
                    rel_tool.ZERO_GIT_SHA,
                    confirm_release=False,
                    ci_check_fn=lambda _r, _s: (True, "ok"),
                )

            # 3. Version mismatch -> blocked
            git("tag", "-a", "v1.0.3", "-m", "Release v1.0.3")
            bad_tag_sha = git("rev-parse", "v1.0.3")
            with self.assertRaisesRegex(RuntimeError, "does not match package.json"):
                rel_tool.verify_release_tag_push(
                    repo,
                    "refs/tags/v1.0.3",
                    bad_tag_sha,
                    rel_tool.ZERO_GIT_SHA,
                    confirm_release=True,
                    ci_check_fn=lambda _r, _s: (True, "ok"),
                )

            # 4. Failing / missing remote CI -> blocked
            with self.assertRaisesRegex(RuntimeError, "no passing"):
                rel_tool.verify_release_tag_push(
                    repo,
                    "refs/tags/v1.0.2",
                    tag_sha,
                    rel_tool.ZERO_GIT_SHA,
                    confirm_release=True,
                    ci_check_fn=lambda _r, _s: (False, "no passing CI run"),
                )

            # 5. Matching annotated tag + confirmation + passing CI -> succeeds!
            resolved = rel_tool.verify_release_tag_push(
                repo,
                "refs/tags/v1.0.2",
                tag_sha,
                rel_tool.ZERO_GIT_SHA,
                confirm_release=True,
                ci_check_fn=lambda _r, sha: (sha == commit_sha, "CI passed"),
            )
            self.assertEqual(resolved, commit_sha)

            # 6. Invalid YYYYMMDDNN build code -> rejected
            with self.assertRaises(ValueError):
                rel_tool.validate_build_number("2026139901")
            with self.assertRaises(ValueError):
                rel_tool.validate_build_number("18096")
            rel_tool.validate_build_number("2026120501")


if __name__ == "__main__":
    unittest.main()
