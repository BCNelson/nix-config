"""affected_hosts.py on a small flake shaped like this one. Needs Nix."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".forgejo/scripts"))
import affected_hosts  # noqa: E402

ALL = {"romeo-2", "whiskey-1", "vor-2"}


def lock(**revs):
    nodes = {n: {"locked": {"rev": r}} for n, r in revs.items()}
    nodes["app"]["inputs"] = {"nixpkgs": ["nixpkgs"], "dep": "dep"}
    return json.dumps({"root": "root", "nodes": {**nodes, "root": {"inputs": {"nixpkgs": "nixpkgs", "app": "app"}}}})


FILES = {
    "flake.nix": """{
  inputs = { };
  outputs = inputs: {
      nixosConfigurations = {
        "romeo-2" = libx.mkHost { hostname = "romeo-2"; usernames = [ "me" ]; };
        "whiskey-1" = libx.mkHost { hostname = "whiskey-1"; usernames = [ ]; };
        "vor-2" = libx.mkHost {
          hostname = "vor-2"; usernames = [ "me" ]; desktop = "kde6";
        };
      };
      pkgs = inputs.nixpkgs;
  };
}
""",
    "flake.lock": lock(nixpkgs="1", app="1", dep="1"),
    "lib/default.nix": "{ }",
    "overlays/default.nix": "{ additions = final: prev: import ../pkgs final; }",
    "pkgs/default.nix": """pkgs: rec {
  tool = pkgs.callPackage ./tool { };
  wrapper = pkgs.callPackage ./wrapper.nix { inherit tool; };
  daemon = pkgs.callPackage ./daemon { };
  unused = pkgs.callPackage ./unused { };
}
""",
    "pkgs/tool/default.nix": "{ stdenv }: stdenv",
    "pkgs/tool/main.go": "package main",
    "pkgs/wrapper.nix": "{ tool }: tool",
    "pkgs/daemon/default.nix": "{ stdenv }: stdenv",
    "pkgs/unused/default.nix": "{ stdenv }: stdenv",
    "modules/nixos/default.nix": "{\n  daemon = import ./daemon;\n}\n",
    "modules/nixos/daemon/default.nix": """{ lib, pkgs, ... }: {
  imports = [ ./extra.nix ];
  options.services.daemon.package = lib.mkPackageOption pkgs "daemon" { };
}""",
    "modules/nixos/daemon/extra.nix": "{ }",
    "home-manager/default.nix": "{ username }: { imports = [ ./${username} ]; }",
    "home-manager/me/default.nix": "{ pkgs, ... }: { home.packages = with pkgs; [ hello ]; }",
    "home-manager/me/desktop.nix": "{ pkgs, ... }: { home.packages = [ pkgs.wrapper ]; }",
    "nixos/default.nix": "{ hostname, ... }: { imports = [ ./${hostname} ]; }",
    "nixos/romeo/default.nix": '{ inputs, ... }: { imports = [ ./web.nix inputs.app.x ]; services.daemon.enable = true; x = ./data.yaml; }',
    "nixos/romeo/web.nix": "{ }",
    "nixos/romeo/data.yaml": "a: 1",
    "nixos/romeo/2.hardware-configuration.nix": "{ }",
    "nixos/whiskey/default.nix": "{ imports = [ ../romeo/web.nix ]; }",
    "nixos/vor/default.nix": '{ repo = "@ROOT@"; }',
    "nixos/vor/2.hardware-configuration.nix": "{ }",
    "secrets/hosts/vor-2/a.age": "x",
    "phones/a.nix": "{ }",
}


class Affected(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.git("init", "-q")
        self.commit(FILES)

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=self.root, check=True, capture_output=True)

    def commit(self, files):
        for path, text in files.items():
            f = self.root / path
            if text is None:
                f.unlink()
                continue
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(text.replace("@ROOT@", str(self.root)))
        self.git("add", "-A")
        self.git("commit", "-qm", "x")

    def change(self, path, text=None):
        """Hosts affected by changing path (appending a newline by default)."""
        self.commit({path: FILES[path] + "\n" if text is None else text})
        return affected_hosts.Repo(self.root).affected("HEAD^").get(path)

    def test_host_file(self):
        self.assertEqual(self.change("nixos/romeo/default.nix"), {"romeo-2"})

    def test_imported_across_hosts(self):
        self.assertEqual(self.change("nixos/romeo/web.nix"), {"romeo-2", "whiskey-1"})

    def test_data_file(self):
        self.assertEqual(self.change("nixos/romeo/data.yaml", "a: 2"), {"romeo-2"})

    def test_whiskey_reads_syncoid(self):
        self.assertEqual(
            self.change("nixos/romeo/default.nix", "{ services.syncoid.enable = true; }"), {"romeo-2", "whiskey-1"}
        )

    def test_whiskey_sees_syncoid_removed(self):
        self.commit({"nixos/vor/default.nix": "{ services.syncoid.enable = true; }"})
        self.assertEqual(self.change("nixos/vor/default.nix", "{ }"), {"vor-2", "whiskey-1"})

    def test_checkout_path_in_a_string_is_no_reference(self):
        self.assertNotIn("vor-2", self.change("nixos/romeo/web.nix"))

    def test_desktop_home_and_nested_package(self):
        self.assertEqual(self.change("home-manager/me/desktop.nix"), {"vor-2"})
        self.assertEqual(self.change("home-manager/me/default.nix"), {"romeo-2", "vor-2"})
        # tool reaches vor only through wrapper; main.go is tool's source.
        self.assertEqual(self.change("pkgs/tool/main.go", "package x"), {"vor-2"})

    def test_module_files_affect_all_but_its_package_only_users(self):
        self.assertEqual(self.change("modules/nixos/daemon/extra.nix"), ALL)
        self.assertEqual(self.change("pkgs/daemon/default.nix"), {"romeo-2"})

    def test_package_list(self):
        old = FILES["pkgs/default.nix"]
        self.assertEqual(self.change("pkgs/default.nix", old.replace("./daemon { }", "./daemon { a = 1; }")), {"romeo-2"})
        self.assertEqual(self.change("pkgs/unused/default.nix"), set())

    def test_lock(self):
        self.assertEqual(self.change("flake.lock", lock(nixpkgs="1", app="1", dep="2")), {"romeo-2"})
        self.assertEqual(self.change("flake.lock", lock(nixpkgs="2", app="1", dep="2")), ALL)

    def test_everything_else(self):
        self.assertEqual(self.change("flake.nix"), ALL)
        self.assertEqual(self.change("secrets/hosts/vor-2/a.age", "y"), {"vor-2"})
        self.assertEqual(self.change("phones/a.nix"), set())
        self.assertEqual(self.change("nixos/new/unknown.nix", "{ }"), ALL)
        self.assertIsNone(self.change("README.md", "hi"))

    def test_deleted_file(self):
        self.commit({"nixos/romeo/data.yaml": None})
        self.assertEqual(affected_hosts.Repo(self.root).affected("HEAD^"), {"nixos/romeo/data.yaml": ALL})

    def test_unparsable_file_makes_its_hosts_always_affected(self):
        self.commit({"nixos/romeo/web.nix": "{ a = ; }"})
        self.assertEqual(self.change("nixos/vor/default.nix", "{ }"), ALL)


if __name__ == "__main__":
    unittest.main()
