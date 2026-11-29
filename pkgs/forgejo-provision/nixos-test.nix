# VM test for modules/nixos/forgejoProvision: one Forgejo, every kind the
# module manages, a second run that must change nothing, then a
# specialisation that drops a secret, a variable, the runner and a tag
# protection and changes a repo field and another protection, which the next
# run must apply (and must leave a hand-made protection alone).
#
# Secrets are root-owned 0400 files, like agenix outputs, so the test also
# proves they reach the forgejo user through LoadCredential.
#
# Run with: nix build .#forgejo-provision-test -L   (needs KVM)
{testers}:
testers.runNixOSTest {
  name = "forgejo-provision";

  nodes.machine = {
    pkgs,
    lib,
    ...
  }: {
    imports = [../../modules/nixos/forgejoProvision];

    virtualisation.memorySize = 2048;
    environment.systemPackages = [pkgs.curl];

    environment.etc = {
      "provision/alice-password" = {
        text = "correct horse battery";
        mode = "0400";
      };
      "provision/org-secret" = {
        text = "s3cret\n";
        mode = "0400";
      };
      "provision/runner" = {
        text = "0123456789abcdef0123456789abcdef01234567";
        mode = "0400";
      };
    };

    services.forgejo = {
      enable = true;
      # What whiskey runs. The module default (forgejo-lts) lacks the admin
      # token API the provisioner uses to clean up after itself.
      package = pkgs.forgejo;
      settings = {
        server = {
          DOMAIN = "localhost";
          HTTP_PORT = 3000;
          ROOT_URL = "http://localhost:3000/";
        };
        actions.ENABLED = true;
      };
    };

    services.forgejo.provision = {
      enable = true;
      users = {
        alice = {
          email = "alice@example.com";
          fullName = "Alice";
          admin = true;
          passwordFile = "/etc/provision/alice-password";
        };
        bot = {
          email = "bot@example.com";
          settings.restricted = true;
        };
      };
      orgs.acme = {
        owners = ["alice"];
        settings = {
          full_name = "Acme";
          visibility = "private";
        };
        actions = {
          secrets.TOKEN = "/etc/provision/org-secret";
          variables.REGION = "home";
        };
      };
      repos = {
        "acme/infra" = {
          create = {
            private = true;
            auto_init = true;
            default_branch = "main";
          };
          settings = {
            description = "infra";
            has_wiki = false;
          };
          actions.variables.ENV = "prod";
          # Write access, or Forgejo won't list bot on a tag protection.
          collaborators.bot = "write";
          tagProtections = {
            "v*".users = ["alice"];
            "rel-*".users = ["alice"];
          };
        };
        "alice/notes".create.auto_init = true;
        # Declared only for something on it; must not be created.
        "alice/elsewhere" = {
          createIfMissing = false;
          tagProtections."v*".users = ["alice"];
        };
      };
      runners.testrunner.secretFile = "/etc/provision/runner";
    };

    specialisation.removed.configuration.services.forgejo.provision = {
      orgs.acme.actions = {
        secrets = lib.mkForce {};
        variables = lib.mkForce {};
      };
      runners = lib.mkForce {};
      repos."acme/infra".settings.description = lib.mkForce "changed";
      repos."acme/infra".tagProtections = lib.mkForce {"v*".users = ["alice" "bot"];};
    };
  };

  testScript = ''
    import json, uuid

    API = "curl -sf -u 'alice:correct horse battery' http://localhost:3000/api/v1"

    def get(path):
        return json.loads(machine.succeed(f"{API}{path}"))

    def status(path):
        return machine.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -u 'alice:correct horse battery' "
            f"http://localhost:3000/api/v1{path}"
        ).strip()

    def last_run_log():
        inv = machine.succeed(
            "systemctl show -p InvocationID --value forgejo-provision.service"
        ).strip()
        return machine.succeed(f"journalctl -o cat _SYSTEMD_INVOCATION_ID={inv}")

    machine.wait_for_unit("forgejo-provision.service")
    print(last_run_log())

    with subtest("users"):
        alice = get("/users/alice")
        assert alice["is_admin"] and alice["full_name"] == "Alice", alice
        assert get("/users/bot")["restricted"]

    with subtest("org, owners, org Actions"):
        org = get("/orgs/acme")
        assert org["full_name"] == "Acme" and org["visibility"] == "private", org
        owners = next(t for t in get("/orgs/acme/teams") if t["name"] == "Owners")
        assert "alice" in [m["login"] for m in get(f"/teams/{owners['id']}/members")]
        assert get("/orgs/acme/actions/variables/REGION")["data"] == "home"
        assert "TOKEN" in [s["name"] for s in get("/orgs/acme/actions/secrets")]

    with subtest("repos"):
        repo = get("/repos/acme/infra")
        assert repo["private"] and not repo["has_wiki"], repo
        assert repo["description"] == "infra" and repo["default_branch"] == "main", repo
        assert get("/repos/acme/infra/actions/variables/ENV")["data"] == "prod"
        assert get("/repos/alice/notes")["owner"]["login"] == "alice"
        assert status("/repos/alice/elsewhere") == "404"

    def tag_protections():
        return {
            t["name_pattern"]: sorted(t["whitelist_usernames"] or [])
            for t in get("/repos/acme/infra/tag_protections")
        }

    with subtest("tag protections"):
        assert tag_protections() == {"v*": ["alice"], "rel-*": ["alice"]}, tag_protections()
        # One made by hand, which the module must never touch.
        machine.succeed(
            f"{API}/repos/acme/infra/tag_protections -X POST -H 'Content-Type: application/json'"
            " -d '{\"name_pattern\": \"manual-*\", \"whitelist_usernames\": [\"alice\"]}'"
        )

    with subtest("runner registered under the UUID derived from its secret"):
        want = str(uuid.UUID(bytes=b"0123456789abcdef"))
        everything = get("/admin/actions/runners")
        runners = [r for r in everything if r["name"] == "testrunner"]
        assert [r["uuid"] for r in runners] == [want], everything

    with subtest("the run's token is gone"):
        assert get("/admin/users/nix-provision/tokens") == []

    with subtest("a second run changes nothing"):
        machine.succeed("systemctl restart forgejo-provision.service")
        log = last_run_log()
        print(log)
        assert "up to date" in log, log
        for word in ("created", "set ", "updated", "removed"):
            assert word not in log, log

    with subtest("dropping things from the config removes them"):
        machine.succeed(
            "/run/booted-system/specialisation/removed/bin/switch-to-configuration test"
        )
        machine.wait_for_unit("forgejo-provision.service")
        print(last_run_log())
        assert status("/orgs/acme/actions/variables/REGION") == "404"
        assert "TOKEN" not in [s["name"] for s in get("/orgs/acme/actions/secrets")]
        assert [r for r in get("/admin/actions/runners") if r["name"] == "testrunner"] == []
        assert get("/repos/acme/infra")["description"] == "changed"
        # rel-* dropped, v* gained a user, manual-* never declared.
        assert tag_protections() == {"v*": ["alice", "bot"], "manual-*": ["alice"]}, tag_protections()
        # Still declared, so still there.
        assert get("/repos/acme/infra/actions/variables/ENV")["data"] == "prod"
  '';
}
