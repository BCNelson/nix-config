"""superseded.py: only a later commit with a CI run of its own replaces a run."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".forgejo/scripts"))
import superseded  # noqa: E402

GLOBS = superseded.push_paths(superseded.WORKFLOW.read_text())


class Superseded(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        self.git("init", "-q", "-b", "main")
        self.first = self.commit("nixos/a.nix")

    def git(self, *args):
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, path, email="me@example.com", message="change"):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a") as f:
            f.write("x\n")
        self.git("add", path)
        self.git("-c", "user.name=t", "-c", f"user.email={email}", "commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def check(self, sha=None):
        return superseded.superseded_by(sha or self.first, "main", GLOBS)

    def test_newest_commit(self):
        self.assertIsNone(self.check())

    def test_later_watched_commit(self):
        self.assertEqual(self.check(), None)
        later = self.commit("flake.lock")
        self.commit("README.md")
        self.assertEqual(self.check(), later)

    def test_later_commit_without_a_run(self):
        self.commit("README.md")
        self.commit("pkgs/x/main.go")
        self.commit("flake.lock", email=superseded.BOT)
        self.commit("b.nix", message="wip [skip ci]")
        self.assertIsNone(self.check())

    def test_not_on_main(self):
        self.commit("b.nix")
        self.git("checkout", "-q", "--orphan", "other")
        self.assertIsNone(self.check(self.commit("c.nix")))
        self.assertIsNone(self.check("0" * 40))

    def test_globs(self):
        self.assertIn("**.nix", GLOBS)
        self.assertIn("flake.lock", GLOBS)

        def watched(path):
            return any(superseded.glob_re(g).match(path) for g in GLOBS)

        for path in ("flake.nix", "a/b/c.nix", "nixos/x.yaml", "nixos/a/b.yaml", ".forgejo/scripts/x.sh"):
            self.assertTrue(watched(path), path)
        for path in ("x.yaml", "pkgs/a/main.go", "flake.lock.bak", "docs/a.md"):
            self.assertFalse(watched(path), path)


if __name__ == "__main__":
    unittest.main()
