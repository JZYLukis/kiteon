import importlib.util
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GUARD_PATH = Path(__file__).resolve().parent / "privacy-guard.py"
spec = importlib.util.spec_from_file_location("privacy_guard", GUARD_PATH)
guard = importlib.util.module_from_spec(spec)
assert spec and spec.loader
spec.loader.exec_module(guard)


def _git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=str(cwd), check=True, capture_output=True)


class PrivacyGuardTests(unittest.TestCase):
    def test_generic_patterns_catch_secrets_and_personal_data(self):
        cases = [
            "ghp_" + "A" * 24,
            "sk-" + "x" * 24,
            "sk-proj-" + "AbCd1234EfGh5678",
            "-----BEGIN " + "RSA " + "PRIVATE KEY-----",
            "alice" + "@" + "163.com",
            "C:\\Users\\" + "realperson\\project",
            "C:\\\\Users\\\\" + "realperson\\\\project",
            "/home/" + "realperson/dev",
            "DESKTOP-" + "AB12CD3",
            "138" + "12345678",
        ]
        for sample in cases:
            with self.subTest(sample=sample):
                self.assertIsNotNone(guard.check_line("test:1", sample, [], []))

    def test_placeholders_and_noreply_do_not_false_positive(self):
        clean_samples = [
            "12345+dev@users.noreply.github.com",
            "docs@example.com",
            "C:\\Users\\<user>\\project",
            "/home/user/project",
            "/Users/username/project",
            "<drive>:\\workspace",
        ]
        for sample in clean_samples:
            with self.subTest(sample=sample):
                self.assertIsNone(guard.check_line("test:1", sample, [], []))

    def test_external_local_patterns_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "local.txt"
            p.write_text("# comment\nEXACT:SecretWorkspace\nREGEX:MYHOST-[0-9]{4}\n", encoding="utf-8")
            exact, regex = guard.load_local_patterns([p])
            self.assertIsNotNone(guard.check_line("a:1", "path/secretworkspace/file", exact, regex))
            self.assertIsNotNone(guard.check_line("a:2", "host=MYHOST-9012", exact, regex))
            self.assertIsNone(guard.check_line("a:3", "normal kiteon line", exact, regex))

    def test_git_identity_and_staged_scan_in_temp_repo(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "person" + "@" + "gmail.com")
            self.assertTrue(guard.check_git_identity(repo))

            _git(repo, "config", "user.email", "dev" + "@" + "company.example")
            self.assertTrue(guard.check_git_identity(repo))

            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")
            self.assertEqual(guard.check_git_identity(repo), [])

            bad_file = repo / "leak.txt"
            bad_file.write_text("token=" + "ghp_" + "Z" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "leak.txt")
            fails, _ = guard.scan_staged(repo, [], [])
            self.assertEqual(len(fails), 1)

            bad_file.write_text("clean content\n", encoding="utf-8")
            _git(repo, "add", "leak.txt")
            fails, _ = guard.scan_staged(repo, [], [])
            self.assertEqual(fails, [])

            # Range scan catches secrets added in an intermediate commit even if removed later
            _git(repo, "commit", "-m", "base")
            base_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            bad_file.write_text("key=" + "sk-ant-" + "A" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "leak.txt")
            _git(repo, "commit", "-m", "leak")
            bad_file.write_text("cleaned\n", encoding="utf-8")
            _git(repo, "add", "leak.txt")
            _git(repo, "commit", "-m", "cleanup")
            head_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            range_fails = guard.scan_range(repo, f"{base_sha}..{head_sha}", [], [])
            self.assertEqual(len(range_fails), 1)

    def test_gradle_property_lookup_allowed_while_hardcoded_password_blocked(self) -> None:
        safe = 'storePassword = keystoreProperties.getProperty("storePassword")'
        self.assertIsNone(guard.check_line("build.gradle.kts:43", safe, [], []))
        placeholder = "storePassword=<keystore-password>"
        self.assertIsNone(guard.check_line("docs:1", placeholder, [], []))
        unsafe = "store" + 'Password = "mySecretPassword123"'
        self.assertIsNotNone(guard.check_line("build.gradle.kts:43", unsafe, [], []))

    def test_round1_hardening_new_ref_head_blobs_commit_meta_paths_and_forbidden_files(self) -> None:
        # Expanded personal email domains caught
        for addr in ["user" + "@" + "proton.me", "user" + "@" + "live.com", "user" + "@" + "yeah.net"]:
            self.assertIsNotNone(guard.check_line("email:1", addr, [], []))

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")

            # 1. Root commit containing a secret, later wiped in commit #2 -> --new-ref MUST still catch root commit!
            secret_file = repo / "notes.txt"
            secret_file.write_text("token=" + "ghp_" + "R" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "notes.txt")
            _git(repo, "commit", "-m", "initial root commit")

            secret_file.write_text("clean\n", encoding="utf-8")
            _git(repo, "add", "notes.txt")
            _git(repo, "commit", "-m", "clean up")
            head_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()

            new_ref_fails = guard.scan_new_ref(repo, head_sha, [], [])
            self.assertTrue(any("GitHub token" in f for f in new_ref_fails))

            # 2. scan_full scans committed HEAD blobs even if working tree was locally scrubbed!
            secret_file.write_text("token=" + "sk-" + "H" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "notes.txt")
            _git(repo, "commit", "-m", "commit with secret in HEAD")
            # Overwrite working tree file without committing
            secret_file.write_text("locally scrubbed\n", encoding="utf-8")
            full_fails = guard.scan_full(repo, [], [])
            self.assertTrue(any("cloud/API key" in f for f in full_fails))

            # 3. Forbidden basenames/extensions (key.properties, google-services.json, .env, .key) & commit message leak
            kp = repo / "key.properties"
            kp.write_text("storeFile=release.jks\n", encoding="utf-8")
            _git(repo, "add", "key.properties")
            staged_fails, _ = guard.scan_staged(repo, [], [])
            self.assertTrue(any("forbidden" in f for f in staged_fails))
            _git(repo, "reset", "HEAD", "key.properties")
            kp.unlink()

            secret_file.write_text("clean again\n", encoding="utf-8")
            _git(repo, "add", "notes.txt")
            base_before_msg = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            _git(repo, "commit", "-m", "fix for " + "alice" + "@" + "proton.me")
            msg_fails = guard.scan_range(repo, f"{base_before_msg}..HEAD", [], [])
            self.assertTrue(any("commit-meta" in f for f in msg_fails))

    def test_round2_hardening_merge_env_tags_remote_binary_and_commit_email(self) -> None:
        # 1. Forbidden .env.* / HMS / publish artifact paths vs allowed .env.example
        for blocked in [
            ".env.local",
            "packages/relay/.env.production",
            "apps/mobile/android/app/agconnect-services.json",
            ".publish-plan.json",
            ".publish-permit.json",
        ]:
            with self.subTest(blocked=blocked):
                self.assertTrue(guard._is_forbidden_path(blocked))
        self.assertFalse(guard._is_forbidden_path(".env.example"))
        self.assertFalse(guard._is_forbidden_path("packages/relay/.env.example"))

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            origin_bare = root / "origin.git"
            public_bare = root / "public.git"
            repo.mkdir()
            _git(root, "init", "--bare", str(origin_bare))
            _git(root, "init", "--bare", str(public_bare))

            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")
            _git(repo, "remote", "add", "origin", str(origin_bare))
            _git(repo, "remote", "add", "public", str(public_bare))

            # Base commit + binary (.jar + extensionless NUL binary) clean check
            (repo / "app.txt").write_text("line1\n", encoding="utf-8")
            (repo / "lib.jar").write_bytes(b"PK\x03\x04\x00" + ("ghp_" + "B" * 24).encode("ascii"))
            (repo / "rawblob").write_bytes(b"\x00\x01\x02" + ("sk-" + "C" * 24).encode("ascii"))
            _git(repo, "add", "app.txt", "lib.jar", "rawblob")
            _git(repo, "commit", "-m", "base with binaries")
            self.assertEqual(guard.scan_full(repo, [], []), [])

            # 2. Merge commit conflict resolution introducing a secret MUST be caught (-m --first-parent)
            base_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            _git(repo, "checkout", "-b", "feature")
            (repo / "app.txt").write_text("feature line\n", encoding="utf-8")
            _git(repo, "add", "app.txt")
            _git(repo, "commit", "-m", "feature edit")

            _git(repo, "checkout", "main")
            (repo / "app.txt").write_text("main line\n", encoding="utf-8")
            _git(repo, "add", "app.txt")
            _git(repo, "commit", "-m", "main edit")

            # Trigger conflict and resolve it by sneaking a secret directly into the merge commit
            res = subprocess.run(["git", "merge", "feature"], cwd=str(repo), capture_output=True)
            self.assertNotEqual(res.returncode, 0)
            (repo / "app.txt").write_text("resolved=" + "ghp_" + "M" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "app.txt")
            _git(repo, "commit", "-m", "merge feature")
            merge_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()

            merge_fails = guard.scan_range(repo, f"{base_sha}..{merge_sha}", [], [])
            self.assertTrue(any("GitHub token" in f for f in merge_fails), f"Expected merge leak catch, got {merge_fails}")

            # 3. Pushing to second remote (`--remote public`) must still scan commits already pushed to `origin`
            _git(repo, "push", "origin", "main")
            # Default --remotes sees origin/main so it finds nothing, whereas --remote public MUST catch the merge leak!
            self.assertEqual(guard.scan_new_ref(repo, merge_sha, [], [], remote_name="origin"), [])
            public_fails = guard.scan_new_ref(repo, merge_sha, [], [], remote_name="public")
            self.assertTrue(any("GitHub token" in f for f in public_fails))

            # 4. Annotated tag with personal tagger email caught by scan_new_ref
            _git(repo, "config", "user.email", "dev" + "@" + "company.example")
            _git(repo, "tag", "-a", "v0.1.0-test", "-m", "release tag")
            tag_sha = guard.run_git(["rev-parse", "v0.1.0-test"], cwd=repo).strip()
            tag_fails = guard.scan_new_ref(repo, tag_sha, [], [], remote_name="origin")
            self.assertTrue(any("tagger email" in f for f in tag_fails), f"Expected tagger email fail, got {tag_fails}")

            # 5. Commit authored with non-noreply corporate email caught by scan_commits
            (repo / "app.txt").write_text("clean\n", encoding="utf-8")
            _git(repo, "add", "app.txt")
            _git(repo, "commit", "-m", "commit with corp email")
            corp_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            email_fails = guard.scan_commits(repo, [corp_sha], [], [])
            self.assertTrue(any("must use @users.noreply.github.com" in f for f in email_fails))

    def test_scan_worktree_catches_uncommitted_and_untracked_leaks_while_respecting_gitignore(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")

            (repo / ".gitignore").write_text("ignored.txt\n", encoding="utf-8")
            (repo / "tracked.txt").write_text("clean\n", encoding="utf-8")
            _git(repo, "add", ".gitignore", "tracked.txt")
            _git(repo, "commit", "-m", "base")

            # Ignored file with secret is excluded (matches git tracking scope)
            (repo / "ignored.txt").write_text("token=" + "ghp_" + "I" * 24 + "\n", encoding="utf-8")
            self.assertEqual(guard.scan_worktree(repo, [], []), [])

            # Untracked non-ignored file with secret IS caught by scan_worktree (unlike scan_full)
            (repo / "new_untracked.txt").write_text("key=" + "sk-" + "U" * 24 + "\n", encoding="utf-8")
            self.assertEqual(guard.scan_full(repo, [], []), [])
            wt_fails = guard.scan_worktree(repo, [], [])
            self.assertTrue(any("new_untracked.txt" in f and "cloud/API key" in f for f in wt_fails))
            (repo / "new_untracked.txt").unlink()

            # Uncommitted edit to tracked file IS caught by scan_worktree
            (repo / "tracked.txt").write_text("email=" + "bob" + "@" + "gmail.com\n", encoding="utf-8")
            wt_fails2 = guard.scan_worktree(repo, [], [])
            self.assertTrue(any("tracked.txt" in f and "personal email" in f for f in wt_fails2))

    def test_isolated_mode_ignores_shadowing_subprocess_module(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            shutil.copy2(GUARD_PATH, tmp_dir / "privacy-guard.py")
            (tmp_dir / "subprocess.py").write_text(
                'print("PWNED")\nraise RuntimeError("PWNED")\n',
                encoding="utf-8",
            )
            res = subprocess.run(
                [sys.executable, "-I", "privacy-guard.py", "--help"],
                cwd=str(tmp_dir),
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertNotIn("PWNED", res.stdout + res.stderr)
            self.assertIn("Kiteon privacy", res.stdout)

    def test_case_insensitive_mixed_slash_and_unc_paths(self) -> None:
        leaky = [
            "c:/users/" + "realperson/project",
            "C:\\users\\" + "realperson\\project",
            "/users/" + "realperson/dev",
            "/HOME/" + "realperson/dev",
            "\\\\fileserver\\Users\\" + "realperson\\docs",
            "\\\\fileserver\\home\\" + "realperson\\docs",
        ]
        for sample in leaky:
            with self.subTest(leaky=sample):
                self.assertIsNotNone(guard.check_line("path:1", sample, [], []))

        safe = [
            "https://example.com/users/" + "alice",
            "\\\\fileserver\\Users\\<user>\\docs",
            "\\\\fileserver\\home\\user\\docs",
            "c:/users/username/project",
            "/HOME/user/project",
        ]
        for sample in safe:
            with self.subTest(safe=sample):
                self.assertIsNone(guard.check_line("path:2", sample, [], []))

    def test_utf16_le_be_bom_and_bomless_detection_across_modes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")

            # Clean base
            (repo / "base.txt").write_text("clean\n", encoding="utf-8")
            (repo / "u16_mod.txt").write_bytes("clean line\n".encode("utf-16"))
            _git(repo, "add", "base.txt", "u16_mod.txt")
            _git(repo, "commit", "-m", "base")

            # 1. Untracked UTF-16LE BOM + BOM-less UTF-16BE in worktree
            (repo / "wt_le_bom.txt").write_bytes(b"\xff\xfe" + ("token=" + "ghp_" + "L" * 24 + "\n").encode("utf-16-le"))
            (repo / "wt_be_nobom.txt").write_bytes(("key=" + "sk-" + "B" * 24 + "\n").encode("utf-16-be"))
            wt_fails = guard.scan_worktree(repo, [], [])
            self.assertTrue(any("wt_le_bom.txt" in f and "GitHub token" in f for f in wt_fails), wt_fails)
            self.assertTrue(any("wt_be_nobom.txt" in f and "cloud/API key" in f for f in wt_fails), wt_fails)

            # 2. Staged added & modified UTF-16 files
            (repo / "u16_mod.txt").write_bytes(
                b"\xff\xfe" + ("clean line\ntoken=" + "ghp_" + "M" * 24 + "\n").encode("utf-16-le")
            )
            _git(repo, "add", "wt_le_bom.txt", "wt_be_nobom.txt", "u16_mod.txt")
            staged_fails, _ = guard.scan_staged(repo, [], [])
            self.assertTrue(any("wt_le_bom.txt" in f for f in staged_fails), staged_fails)
            self.assertTrue(any("wt_be_nobom.txt" in f for f in staged_fails), staged_fails)
            self.assertTrue(any("u16_mod.txt" in f for f in staged_fails), staged_fails)

            # 3. Committed UTF-16 caught by scan_commits and scan_full
            base_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            _git(repo, "commit", "-m", "commit utf16 secrets")
            head_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            commit_fails = guard.scan_range(repo, f"{base_sha}..{head_sha}", [], [])
            self.assertTrue(any("wt_le_bom.txt" in f for f in commit_fails), commit_fails)
            self.assertTrue(any("u16_mod.txt" in f for f in commit_fails), commit_fails)
            full_fails = guard.scan_full(repo, [], [])
            self.assertTrue(any("wt_be_nobom.txt" in f for f in full_fails), full_fails)

    def test_gitattributes_minus_diff_bypass_blocked_in_staged_and_commits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")

            (repo / ".gitattributes").write_text("*.secret -diff\n", encoding="utf-8")
            (repo / "app.secret").write_text("safe=1\n", encoding="utf-8")
            _git(repo, "add", ".gitattributes", "app.secret")
            _git(repo, "commit", "-m", "base")
            base_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()

            (repo / "app.secret").write_text("token=" + "ghp_" + "D" * 24 + "\n", encoding="utf-8")
            _git(repo, "add", "app.secret")
            staged_fails, _ = guard.scan_staged(repo, [], [])
            self.assertTrue(any("app.secret" in f and "GitHub token" in f for f in staged_fails), staged_fails)

            _git(repo, "commit", "-m", "sneak past -diff")
            head_sha = guard.run_git(["rev-parse", "HEAD"], cwd=repo).strip()
            range_fails = guard.scan_range(repo, f"{base_sha}..{head_sha}", [], [])
            self.assertTrue(any("app.secret" in f and "GitHub token" in f for f in range_fails), range_fails)

    def test_scan_full_handles_submodule_gitlink_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sub = root / "sub"
            repo = root / "repo"
            sub.mkdir()
            repo.mkdir()

            _git(sub, "init", "-b", "main")
            _git(sub, "config", "user.name", "tester")
            _git(sub, "config", "user.email", "12345+tester@users.noreply.github.com")
            (sub / "lib.txt").write_text("sub clean\n", encoding="utf-8")
            _git(sub, "add", "lib.txt")
            _git(sub, "commit", "-m", "sub init")
            sub_sha = guard.run_git(["rev-parse", "HEAD"], cwd=sub).strip()

            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")
            (repo / "main.txt").write_text("repo clean\n", encoding="utf-8")
            _git(repo, "add", "main.txt")
            _git(repo, "update-index", "--add", "--cacheinfo", f"160000,{sub_sha},vendor/sub")
            _git(repo, "commit", "-m", "add gitlink")

            self.assertEqual(guard.scan_full(repo, [], []), [])
            self.assertEqual(guard.scan_worktree(repo, [], []), [])

    def test_p2_forbidden_exts_author_name_symlink_target_and_redacted_output(self) -> None:
        # 1. .mobileprovision and .p8 blocked
        for blocked in ("ios/dev.mobileprovision", "keys/AuthKey_ABC.p8"):
            self.assertTrue(guard._is_forbidden_path(blocked), blocked)

        # 2. Sensitive snippets are redacted in check_line & check_git_identity output
        secret_tok = "ghp_" + "SecretTokenValue999999999"
        tok_hit = guard.check_line("cfg:1", f"token={secret_tok}", [], [])
        assert tok_hit is not None
        self.assertIn("ghp_***", tok_hit)
        self.assertNotIn("SecretTokenValue", tok_hit)

        pw_hit = guard.check_line("gradle:1", "store" + "Password=SuperSecretPassword123", [], [])
        assert pw_hit is not None
        self.assertIn("store" + "Password=***", pw_hit)
        self.assertNotIn("SuperSecretPassword123", pw_hit)

        home_hit = guard.check_line("doc:1", "C:\\Users\\" + "alice_real\\proj", [], [])
        assert home_hit is not None
        self.assertIn("<redacted>", home_hit)
        self.assertNotIn("alice_real", home_hit)

        email_hit = guard.check_line("mail:1", "alice" + "@" + "gmail.com", [], [])
        assert email_hit is not None
        self.assertIn("a***@" + "gmail.com", email_hit)
        self.assertNotIn("alice@", email_hit)

        # 3. check_git_identity checks user.name against exact/regex/personal-email & redacts email
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "RealAuthorName")
            _git(repo, "config", "user.email", "bob" + "@" + "gmail.com")
            id_fails = guard.check_git_identity(repo, exact_terms=["RealAuthorName"])
            self.assertTrue(any("user.name" in f for f in id_fails), id_fails)
            self.assertTrue(any(("b***@" + "gmail.com") in f for f in id_fails), id_fails)
            self.assertFalse(any(("bob@" + "gmail.com") in f for f in id_fails), id_fails)

        # 4. scan_worktree inspects symlink target and emits a stderr note
        import io
        from contextlib import redirect_stderr
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _git(repo, "init", "-b", "main")
            _git(repo, "config", "user.name", "tester")
            _git(repo, "config", "user.email", "12345+tester@users.noreply.github.com")
            link_path = repo / "ext_link"
            link_path.write_text("placeholder\n", encoding="utf-8")
            _git(repo, "add", "ext_link")
            _git(repo, "commit", "-m", "base")

            err_buf = io.StringIO()
            with mock.patch.object(Path, "is_symlink", autospec=True, side_effect=lambda p: p.name == "ext_link"), \
                 mock.patch.object(guard.os, "readlink", return_value="C:\\Users\\" + "realperson\\secret"):
                with redirect_stderr(err_buf):
                    wt_fails = guard.scan_worktree(repo, [], [])
            self.assertIn("skipping symlink ext_link", err_buf.getvalue())
            self.assertTrue(any("symlink-target" in f and "<redacted>" in f for f in wt_fails), wt_fails)
            self.assertFalse(any("realperson" in f for f in wt_fails), wt_fails)


if __name__ == "__main__":
    unittest.main()
