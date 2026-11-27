import importlib.util
import subprocess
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


if __name__ == "__main__":
    unittest.main()
