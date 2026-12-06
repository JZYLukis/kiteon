#!/usr/bin/env python3
"""Unit tests for tools/check_repo_hygiene.py."""

from __future__ import annotations

import importlib.util
import os
import pathlib
import tempfile
import unittest
from unittest import mock

TOOLS_DIR = pathlib.Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("check_repo_hygiene", TOOLS_DIR / "check_repo_hygiene.py")
assert SPEC is not None and SPEC.loader is not None
hygiene = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hygiene)


class CheckRepoHygieneTests(unittest.TestCase):
    def setUp(self) -> None:
        # Prevent synthetic unit-test fixtures from emitting real ::error::/::warning::
        # annotations or polluting GITHUB_STEP_SUMMARY when running inside GitHub Actions.
        self._env_patch = mock.patch.dict(
            os.environ,
            {"GITHUB_ACTIONS": "", "GITHUB_STEP_SUMMARY": ""},
            clear=False,
        )
        self._env_patch.start()

    def tearDown(self) -> None:
        self._env_patch.stop()

    def test_file_size_scan_excludes_tests_and_dist_and_supports_strict(self) -> None:
        with tempfile.TemporaryDirectory(prefix="kiteon-hygiene-") as tmp:
            root = pathlib.Path(tmp)
            (root / "packages" / "demo" / "src").mkdir(parents=True)
            (root / "packages" / "demo" / "test").mkdir(parents=True)
            (root / "packages" / "demo" / "dist" / "src").mkdir(parents=True)
            (root / "apps" / "mobile" / "lib" / "ui").mkdir(parents=True)

            (root / "packages" / "demo" / "src" / "small.ts").write_text("const a = 1;\n" * 10, encoding="utf-8")
            (root / "packages" / "demo" / "src" / "huge.ts").write_text("const b = 2;\n" * 120, encoding="utf-8")
            (root / "packages" / "demo" / "test" / "huge.test.ts").write_text("const c = 3;\n" * 500, encoding="utf-8")
            (root / "packages" / "demo" / "dist" / "src" / "huge.js").write_text("const d = 4;\n" * 500, encoding="utf-8")
            (root / "apps" / "mobile" / "lib" / "ui" / "giant.dart").write_text("// line\n" * 200, encoding="utf-8")

            total, oversized = hygiene.scan_source_file_sizes(root, warn_lines=100)
            self.assertEqual(total, 3)
            self.assertEqual(
                oversized,
                [
                    (200, "apps/mobile/lib/ui/giant.dart"),
                    (120, "packages/demo/src/huge.ts"),
                ],
            )
            self.assertEqual(hygiene.run_file_size_check(root, warn_lines=100, strict=False), 0)
            self.assertEqual(hygiene.run_file_size_check(root, warn_lines=100, strict=True), 1)
            self.assertEqual(hygiene.run_file_size_check(root, warn_lines=300, strict=True), 0)

    def test_lcov_merge_normalizes_windows_paths_and_enforces_floor(self) -> None:
        with tempfile.TemporaryDirectory(prefix="kiteon-lcov-") as tmp:
            root = pathlib.Path(tmp)
            lcov1 = root / "part1.lcov"
            lcov2 = root / "part2.lcov"
            lcov1.write_text(
                "\n".join(
                    [
                        "TN:",
                        "SF:apps\\mobile\\lib\\core\\alpha.dart",
                        "DA:1,1",
                        "DA:2,0",
                        "DA:3,0",
                        "DA:4,0",
                        "end_of_record",
                        "SF:apps\\mobile\\test\\ignored_test.dart",
                        "DA:1,0",
                        "end_of_record",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            lcov2.write_text(
                "\n".join(
                    [
                        "TN:",
                        f"SF:{root / 'apps' / 'mobile' / 'lib' / 'core' / 'alpha.dart'}",
                        "DA:1,0",
                        "DA:2,3",
                        "DA:3,1",
                        "DA:4,0",
                        "end_of_record",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )

            merged = hygiene.parse_lcov_files([lcov1, lcov2], repo_root=root)
            self.assertEqual(list(merged.keys()), ["apps/mobile/lib/core/alpha.dart"])
            # Lines 1, 2, 3 hit across merged runs; line 4 unhit => 3/4 = 75%
            self.assertEqual(merged["apps/mobile/lib/core/alpha.dart"], {1: 1, 2: 3, 3: 1, 4: 0})
            self.assertEqual(
                hygiene.summarize_and_check_lcov([lcov1, lcov2], repo_root=root, label="Test", min_line_pct=75.0),
                0,
            )
            self.assertEqual(
                hygiene.summarize_and_check_lcov([lcov1, lcov2], repo_root=root, label="Test", min_line_pct=80.0),
                1,
            )

    def test_lcov_empty_or_missing_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="kiteon-lcov-empty-") as tmp:
            root = pathlib.Path(tmp)
            empty_lcov = root / "empty.lcov"
            empty_lcov.write_text("TN:\n", encoding="utf-8")
            self.assertEqual(
                hygiene.summarize_and_check_lcov([empty_lcov], repo_root=root, label="Empty", min_line_pct=0.0),
                1,
            )
            self.assertEqual(
                hygiene.summarize_and_check_lcov([root / "missing.lcov"], repo_root=root, label="Missing", min_line_pct=0.0),
                1,
            )


if __name__ == "__main__":
    unittest.main()
