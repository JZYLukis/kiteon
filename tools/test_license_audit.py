import importlib.util
import json
import pathlib
import tempfile
import unittest

_MOD_PATH = pathlib.Path(__file__).resolve().parent / "license-audit.py"
_SPEC = importlib.util.spec_from_file_location("license_audit", _MOD_PATH)
assert _SPEC and _SPEC.loader
license_audit = importlib.util.module_from_spec(_SPEC)
import sys

sys.modules["license_audit"] = license_audit
_SPEC.loader.exec_module(license_audit)


class SpdxEvaluationTests(unittest.TestCase):
    def test_accepts_permissive_spdx_licenses(self) -> None:
        for expr in (
            "MIT",
            "Apache-2.0",
            "BSD-2-Clause",
            "BSD-3-Clause",
            "ISC",
            "Unlicense",
            "0BSD",
            "CC0-1.0",
            "(MIT OR Apache-2.0)",
            "(MIT AND BSD-3-Clause)",
            "(GPL-2.0-only OR MIT)",
        ):
            ok, reason = license_audit.evaluate_spdx_expression(expr)
            self.assertTrue(ok, f"Expected {expr!r} to pass, got: {reason}")

    def test_rejects_copyleft_and_malformed_expressions(self) -> None:
        for expr in (
            "",
            "GPL-2.0-only",
            "GPL-3.0-or-later",
            "AGPL-3.0-only",
            "LGPL-2.1-only",
            "MPL-2.0",
            "(MIT AND GPL-3.0-only)",
            "GPL-2.0-only WITH Classpath-exception-2.0",
            "(MIT OR",
            "UNKNOWN",
            "MIT ; DROP TABLE",
        ):
            ok, _ = license_audit.evaluate_spdx_expression(expr)
            self.assertFalse(ok, f"Expected {expr!r} to be rejected")


class LicenseTextClassificationTests(unittest.TestCase):
    def test_classifies_common_licenses(self) -> None:
        self.assertEqual(
            license_audit.classify_license_text(
                "Apache License\nVersion 2.0, January 2004\nhttp://www.apache.org/licenses/"
            ),
            "Apache-2.0",
        )
        self.assertEqual(
            license_audit.classify_license_text(
                "Permission is hereby granted, free of charge, to any person obtaining a copy "
                "to deal in the Software without restriction, including without limitation the rights"
            ),
            "MIT",
        )
        self.assertEqual(
            license_audit.classify_license_text(
                "Redistribution and use in source and binary forms, with or without modification, "
                "are permitted provided that the following conditions are met: Neither the name of "
                "the copyright holder nor the names of its contributors may be used to endorse or promote products."
            ),
            "BSD-3-Clause",
        )
        self.assertEqual(
            license_audit.classify_license_text(
                "Mozilla Public License Version 2.0\n"
                "1.12. Secondary License means either the GNU General Public License, Version 2.0, "
                "the GNU Lesser General Public License, Version 2.1, or the GNU Affero General Public License, Version 3.0."
            ),
            "MPL-2.0",
        )
        self.assertEqual(
            license_audit.classify_license_text("GNU GENERAL PUBLIC LICENSE Version 3"),
            "GPL",
        )
        self.assertEqual(
            license_audit.classify_license_text("GNU AFFERO GENERAL PUBLIC LICENSE Version 3"),
            "AGPL",
        )
        self.assertEqual(
            license_audit.classify_license_text("GNU LESSER GENERAL PUBLIC LICENSE Version 2.1"),
            "LGPL",
        )
        self.assertEqual(license_audit.classify_license_text(""), "UNKNOWN")

    def test_adversarial_dual_copyleft_and_bsd4_rejected(self) -> None:
        # P1 #2: Apache header followed by GPL body must be classified as GPL, not Apache-2.0
        dual_text = (
            "Apache License Version 2.0\n"
            + ("Notice line.\n" * 40)
            + "GNU GENERAL PUBLIC LICENSE Version 3"
        )
        self.assertEqual(license_audit.classify_license_text(dual_text), "GPL")
        # P3 #8: BSD-4-Clause with advertising clause must NOT be classified as BSD-3-Clause
        bsd4_text = (
            "Redistribution and use in source and binary forms, with or without modification, "
            "are permitted provided that: All advertising materials mentioning features or use "
            "of this software must display the following acknowledgement. Neither the name of X."
        )
        self.assertEqual(license_audit.classify_license_text(bsd4_text), "BSD-4-Clause")
        ok, _ = license_audit.evaluate_spdx_expression("BSD-4-Clause")
        self.assertFalse(ok)
        # P3 #9: OR/AND diagnostic precision
        ok_or, reason_or = license_audit.evaluate_spdx_expression("(GPL-3.0-only OR MIT)")
        self.assertTrue(ok_or)
        self.assertEqual(reason_or, "MIT")
        ok_and, reason_and = license_audit.evaluate_spdx_expression("(MIT AND GPL-3.0-only)")
        self.assertFalse(ok_and)
        self.assertNotIn("MIT", reason_and)

    def test_p2_riders_and_unlicense_commercial_or_noncommercial(self) -> None:
        mit_base = (
            "Permission is hereby granted, free of charge, to any person obtaining a copy "
            "to deal in the Software without restriction, including without limitation the rights\n"
        )
        self.assertEqual(
            license_audit.classify_license_text(mit_base + "Commons Clause License Condition v1.0"),
            "NON_PERMISSIVE_RIDER",
        )
        self.assertEqual(
            license_audit.classify_license_text(mit_base + "This is a Source Available license."),
            "NON_PERMISSIVE_RIDER",
        )
        self.assertEqual(
            license_audit.classify_license_text(mit_base + "Licensed for Non-Commercial use only."),
            "NON_PERMISSIVE_RIDER",
        )
        unlicense_text = (
            "This is free and unencumbered software released into the public domain.\n"
            "Anyone is free to use this software, commercial or non-commercial, and by any means."
        )
        self.assertEqual(license_audit.classify_license_text(unlicense_text), "Unlicense")


class EcosystemAuditTests(unittest.TestCase):
    def test_node_lockfile_rejects_gpl_and_skips_workspace_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            lock = {
                "lockfileVersion": 3,
                "packages": {
                    "": {"name": "demo"},
                    "node_modules/@kiteon/protocol": {"resolved": "packages/protocol", "link": True},
                    "node_modules/good-mit": {"version": "1.0.0", "license": "MIT"},
                    "node_modules/bad-gpl": {"version": "2.0.0", "license": "GPL-3.0-only"},
                },
            }
            (root / "package-lock.json").write_text(json.dumps(lock), encoding="utf-8")
            # Create workspace package.json with Apache-2.0 so valid internal workspace link passes
            ws_dir = root / "packages" / "protocol"
            ws_dir.mkdir(parents=True)
            (ws_dir / "package.json").write_text(json.dumps({"name": "@kiteon/protocol", "license": "Apache-2.0"}), encoding="utf-8")
            items = license_audit.audit_node_lockfile(root)
            by_name = {i.name: i for i in items}
            self.assertNotIn("@kiteon/protocol", by_name)
            self.assertEqual(by_name["good-mit"].status, "ok")
            self.assertEqual(by_name["bad-gpl"].status, "fail")

    def test_node_lockfile_rejects_v1_missing_packages_and_external_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            # P1 #3: v1 lockfile without "packages" must fail closed
            (root / "package-lock.json").write_text(json.dumps({"lockfileVersion": 1, "dependencies": {}}), encoding="utf-8")
            items = license_audit.audit_node_lockfile(root)
            self.assertEqual(len(items), 1)
            self.assertEqual(items[0].status, "fail")

            # P2 #4: External link outside repo must fail closed, and colliding (name, ver, scope)
            # with different licenses must not hide the failing entry
            lock = {
                "lockfileVersion": 3,
                "packages": {
                    "": {"name": "demo"},
                    "node_modules/ext-link": {"resolved": "../outside-gpl", "link": True},
                    "node_modules/dup-pkg": {"version": "1.0.0", "license": "MIT"},
                    "node_modules/other/node_modules/dup-pkg": {"version": "1.0.0", "license": "GPL-3.0-only"},
                },
            }
            (root / "package-lock.json").write_text(json.dumps(lock), encoding="utf-8")
            items2 = license_audit.audit_node_lockfile(root)
            self.assertTrue(any(i.name == "ext-link" and i.status == "fail" for i in items2))
            self.assertTrue(any(i.name == "dup-pkg" and i.license == "GPL-3.0-only" and i.status == "fail" for i in items2))

    def test_dart_audit_handles_pinned_exception_and_rejects_unpinned_mpl_or_gpl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            proj = root / "app"
            (proj / ".dart_tool").mkdir(parents=True)
            pkg_mit = root / "cache" / "good_pkg"
            pkg_dbus = root / "cache" / "dbus"
            pkg_bad_mpl = root / "cache" / "other_mpl"
            for d in (pkg_mit, pkg_dbus, pkg_bad_mpl):
                d.mkdir(parents=True)

            (pkg_mit / "LICENSE").write_text(
                "Permission is hereby granted, free of charge, to deal without restriction, including without limitation.",
                encoding="utf-8",
            )
            (pkg_dbus / "LICENSE").write_text("Mozilla Public License Version 2.0", encoding="utf-8")
            (pkg_bad_mpl / "LICENSE").write_text("Mozilla Public License Version 2.0", encoding="utf-8")

            (proj / "pubspec.lock").write_text(
                "\n".join(
                    [
                        "packages:",
                        "  good_pkg:",
                        "    dependency: \"direct main\"",
                        "    source: hosted",
                        "    version: \"1.0.0\"",
                        "  dbus:",
                        "    dependency: transitive",
                        "    source: hosted",
                        "    version: \"0.7.11\"",
                        "  other_mpl:",
                        "    dependency: transitive",
                        "    source: hosted",
                        "    version: \"0.1.0\"",
                    ]
                ),
                encoding="utf-8",
            )
            cfg = {
                "configVersion": 2,
                "packages": [
                    {"name": "good_pkg", "rootUri": pkg_mit.resolve().as_uri()},
                    {"name": "dbus", "rootUri": pkg_dbus.resolve().as_uri()},
                    {"name": "other_mpl", "rootUri": pkg_bad_mpl.resolve().as_uri()},
                ],
            }
            (proj / ".dart_tool" / "package_config.json").write_text(json.dumps(cfg), encoding="utf-8")

            items = license_audit.audit_dart_project(proj, "app")
            by_name = {i.name: i for i in items}
            self.assertEqual(by_name["good_pkg"].status, "ok")
            self.assertEqual(by_name["dbus"].status, "exception")
            self.assertEqual(by_name["other_mpl"].status, "fail")

    def test_gradle_audit_interpolates_version_and_rejects_unaudited_dep(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gradle = pathlib.Path(tmp) / "build.gradle.kts"
            gradle.write_text(
                "\n".join(
                    [
                        "dependencies {",
                        '    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")',
                        '    val ver = "9.9.9"',
                        '    val version = "1.4.2"',
                        '    implementation("androidx.camera:camera-core:$version")',
                        "    debugImplementation(",
                        '        platform("com.example:multiline-unreviewed:$ver")',
                        "    )",
                        '    /* implementation("com.ignored:commented-out:1.0.0") */',
                        "}",
                    ]
                ),
                encoding="utf-8",
            )
            items = license_audit.audit_android_gradle(gradle)
            by_name = {i.name: i for i in items}
            self.assertEqual(by_name["com.android.tools:desugar_jdk_libs"].status, "exception")
            self.assertEqual(by_name["androidx.camera:camera-core"].status, "ok")
            self.assertEqual(by_name["androidx.camera:camera-core"].version, "1.4.2")
            self.assertEqual(by_name["com.example:multiline-unreviewed"].status, "fail")
            self.assertEqual(by_name["com.example:multiline-unreviewed"].version, "9.9.9")
            self.assertNotIn("com.ignored:commented-out", by_name)

    def test_resolve_package_config_uri_handles_posix_and_relative_uris(self) -> None:
        cfg = pathlib.Path("/workspace/apps/mobile/.dart_tool/package_config.json")
        rel = license_audit._resolve_package_config_uri(cfg, "../packages/kiteon_client")
        self.assertTrue(str(rel).replace("\\", "/").endswith("/apps/mobile/packages/kiteon_client"))
        posix_abs = license_audit._resolve_package_config_uri(cfg, "file:///opt/pub-cache/pkg")
        self.assertEqual(posix_abs.as_posix(), "/opt/pub-cache/pkg")

    def test_verify_root_license_checks_verbatim_apache2_and_rejects_modified_text(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parent.parent
        self.assertIsNone(license_audit.verify_root_license(repo_root))

        with tempfile.TemporaryDirectory() as tmp:
            troot = pathlib.Path(tmp)
            # Missing LICENSE fails
            self.assertIsNotNone(license_audit.verify_root_license(troot))
            # Modified LICENSE fails
            (troot / "LICENSE").write_text("Apache License Version 2.0 (paraphrased)\n", encoding="utf-8")
            (troot / "NOTICE").write_text("Kiteon\n", encoding="utf-8")
            self.assertIsNotNone(license_audit.verify_root_license(troot))
            # Canonical LICENSE with CRLF passes when NOTICE exists
            canonical = (repo_root / "LICENSE").read_bytes().replace(b"\r\n", b"\n")
            (troot / "LICENSE").write_bytes(canonical.replace(b"\n", b"\r\n"))
            self.assertIsNone(license_audit.verify_root_license(troot))
            # Missing NOTICE fails
            (troot / "NOTICE").unlink()
            self.assertIsNotNone(license_audit.verify_root_license(troot))

            # CLI --json mode returns exit code 1 and rootLicenseOk=false when LICENSE is tampered
            (troot / "LICENSE").write_text("Modified\n", encoding="utf-8")
            (troot / "NOTICE").write_text("Kiteon\n", encoding="utf-8")
            (troot / "apps" / "mobile" / "android" / "app").mkdir(parents=True)
            (troot / "apps" / "mobile" / "android" / "app" / "build.gradle.kts").write_text(
                "dependencies {}\n", encoding="utf-8"
            )
            import io
            from contextlib import redirect_stdout
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = license_audit.main(["--repo-root", str(troot), "--skip-node", "--skip-dart", "--json"])
            self.assertEqual(rc, 1)
            report = json.loads(buf.getvalue())
            self.assertFalse(report["ok"])
            self.assertFalse(report["rootLicenseOk"])
            self.assertIn("verbatim Apache-2.0", report["rootLicenseError"])

    def test_p2_node_lockfile_inspects_disk_license_file_and_dart_sdk_allowlist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            pkg_dir = root / "node_modules" / "mit-with-commons"
            pkg_dir.mkdir(parents=True)
            (pkg_dir / "LICENSE").write_text(
                "Permission is hereby granted, free of charge, to any person obtaining a copy "
                "to deal in the Software without restriction, including without limitation the rights.\n"
                "The Software may not be sold under the Commons Clause.\n",
                encoding="utf-8",
            )
            lock = {
                "lockfileVersion": 3,
                "packages": {
                    "": {"name": "demo"},
                    "node_modules/mit-with-commons": {"version": "1.0.0", "license": "MIT"},
                },
            }
            (root / "package-lock.json").write_text(json.dumps(lock), encoding="utf-8")
            items = license_audit.audit_node_lockfile(root)
            self.assertEqual(len(items), 1)
            self.assertEqual(items[0].status, "fail")
            self.assertEqual(items[0].license, "NON_PERMISSIVE_RIDER")

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            proj = root / "app"
            (proj / ".dart_tool").mkdir(parents=True)
            (proj / "pubspec.lock").write_text(
                "packages:\n"
                "  custom_sdk_pkg:\n"
                "    dependency: \"direct main\"\n"
                "    source: sdk\n"
                "    version: \"1.0.0\"\n",
                encoding="utf-8",
            )
            (proj / ".dart_tool" / "package_config.json").write_text(
                json.dumps({"configVersion": 2, "packages": []}),
                encoding="utf-8",
            )
            items = license_audit.audit_dart_project(proj, "app")
            self.assertEqual(len(items), 1)
            self.assertEqual(items[0].status, "fail")
            self.assertEqual(items[0].license, "UNRESOLVED")


if __name__ == "__main__":
    unittest.main()
