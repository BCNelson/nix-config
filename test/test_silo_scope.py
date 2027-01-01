"""The Silo and openNutrition shortcuts must not ship unrelated changes waiting on main."""

from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / ".forgejo/scripts/pkg-only.sh"


class SiloScope(unittest.TestCase):
    def test_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                subprocess.run(["git", *args], cwd=tmp, check=True)

            def commit(path):
                file = Path(tmp, path)
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("fixture")
                git("add", path)
                git("-c", "user.name=test", "-c", "user.email=test@example.org",
                    "commit", "-qm", "fixture", "--", path)

            def allowed():
                return subprocess.run(["bash", SCRIPT, "auto-update", "pkgs/silo"], cwd=tmp).returncode == 0

            git("init", "-q")
            commit("flake.nix")
            git("branch", "auto-update")
            self.assertTrue(allowed())  # clean base for the daily job
            commit("pkgs/silo/server.json")
            self.assertTrue(allowed())
            commit("pkgs/silo-holyarrs/default.nix")
            self.assertFalse(allowed())
            commit("pkgs/silo/update.sh")
            self.assertFalse(allowed())  # Silo-only tip, mixed range
