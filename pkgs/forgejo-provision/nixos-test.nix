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
    environment.systemPackages = [pkgs.curl pkgs.sqlite];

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

    # A stand-in OpenID provider that signs in whoever /tmp/oidc-user names.
    # Forgejo's OIDC client doesn't check the ID token's signature.
    systemd.services.mock-oidc = {
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${pkgs.writeText "mock-oidc.py" ''
        import base64, json, time, urllib.parse
        from http.server import BaseHTTPRequestHandler, HTTPServer

        ISS = "http://localhost:9900"

        def claims():
            name = open("/tmp/oidc-user").read().strip()
            return {"iss": ISS, "aud": "forgejo", "sub": "uuid-" + name,
                    "exp": int(time.time()) + 600, "iat": int(time.time()),
                    "preferred_username": name, "name": name.title(),
                    "email": name + "@family.example"}

        def b64(x):
            return base64.urlsafe_b64encode(json.dumps(x).encode()).rstrip(b"=").decode()

        class H(BaseHTTPRequestHandler):
            def reply(self, obj):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(obj).encode())

            def do_GET(self):
                url = urllib.parse.urlparse(self.path)
                if url.path == "/.well-known/openid-configuration":
                    self.reply({"issuer": ISS, "authorization_endpoint": ISS + "/authorize",
                                "token_endpoint": ISS + "/token", "userinfo_endpoint": ISS + "/userinfo"})
                elif url.path == "/authorize":
                    q = dict(urllib.parse.parse_qsl(url.query))
                    self.send_response(302)
                    self.send_header("Location", q["redirect_uri"] + "?" + urllib.parse.urlencode(
                        {"code": "c", "state": q["state"]}))
                    self.end_headers()
                else:
                    self.reply(claims())

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                basic = base64.b64decode(self.headers.get("Authorization", "Basic ").split()[-1] if self.headers.get("Authorization") else "").decode()
                if "oidc-s3cret" not in body + basic:
                    self.send_error(401)
                    return
                self.reply({"access_token": "a", "token_type": "Bearer", "expires_in": 600,
                            "id_token": b64({"alg": "none"}) + "." + b64(claims()) + ".x"})

        HTTPServer(("127.0.0.1", 9900), H).serve_forever()
      ''}";
    };
    environment.etc."provision/movable-runner" = {
      text = "fedcba9876543210fedcba9876543210fedcba98";
      mode = "0400";
    };
    environment.etc."provision/oidc-secret" = {
      text = "oidc-s3cret\n";
      mode = "0400";
    };
    services.forgejo.provision.loginSources.authentik = {
      clientId = "forgejo";
      clientSecretFile = "/etc/provision/oidc-secret";
      discoveryUrl = "http://localhost:9900/.well-known/openid-configuration";
    };
    # As on whiskey (nixos/whiskey/services/forgejo.nix).
    services.forgejo.settings = {
      service.DISABLE_REGISTRATION = true;
      admin.DISABLE_REGULAR_ORG_CREATION = true;
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        USERNAME = "preferred_username";
        ACCOUNT_LINKING = "login";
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
        carol = {
          email = "carol@example.com";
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
      # Global here, scoped to an org by the specialisation.
      runners.movable.secretFile = "/etc/provision/movable-runner";
    };

    specialisation.removed.configuration.services.forgejo.provision = {
      orgs.acme.actions = {
        secrets = lib.mkForce {};
        variables = lib.mkForce {};
      };
      runners = lib.mkForce {
        movable = {
          secretFile = "/etc/provision/movable-runner";
          scope = "acme";
        };
      };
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

    def movable():
        return machine.succeed(
            "sqlite3 /var/lib/forgejo/data/forgejo.db \"select r.id, r.uuid, coalesce(u.name, 'global')"
            " from action_runner r left join user u on u.id = r.owner_id where r.name = 'movable'\""
        ).strip().split("|")

    before = movable()
    assert before[2] == "global", before

    with subtest("only admins create organizations"):
        code = machine.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -u 'carol:correct horse battery' -X POST"
            " -H 'Content-Type: application/json' -d '{\"username\": \"carolorg\"}'"
            " http://localhost:3000/api/v1/orgs"
        ).strip()
        assert code == "403", code
        assert status("/orgs/carolorg") == "404"

    with subtest("the run's token is gone"):
        assert get("/admin/users/nix-provision/tokens") == []

    def sso(user):
        """Sign in through the mock provider; where the browser ends up."""
        machine.succeed(f"echo {user} > /tmp/oidc-user; rm -f /tmp/jar")
        return machine.succeed(
            "curl -sS -L -c /tmp/jar -b /tmp/jar -o /tmp/page -w '%{http_code} %{url_effective}'"
            " http://localhost:3000/user/oauth2/authentik"
        ).strip()

    with subtest("first SSO sign-in creates the account, with registration closed"):
        machine.wait_for_open_port(9900)
        assert "/user/oauth2/authentik" in machine.succeed("curl -sf http://localhost:3000/user/login")
        where = sso("aaron")
        assert where.startswith("200 ") and "link_account" not in where, where
        aaron = get("/users/aaron")
        assert aaron["email"] == "aaron@family.example" and not aaron["is_admin"], aaron
        assert "aaron" in machine.succeed("curl -sfL -b /tmp/jar http://localhost:3000/user/settings")
        # And again, now as an existing account.
        assert "link_account" not in sso("aaron")

    with subtest("SSO can't take over an existing account by name"):
        where = sso("nix-provision")
        assert where.endswith("/user/link_account"), where
        settings = machine.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -b /tmp/jar http://localhost:3000/user/settings"
        ).strip()
        assert settings == "303", settings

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
        # Same registration, now limited to acme's repos.
        assert movable() == [before[0], before[1], "acme"], movable()
        assert get("/repos/acme/infra")["description"] == "changed"
        # rel-* dropped, v* gained a user, manual-* never declared.
        assert tag_protections() == {"v*": ["alice", "bot"], "manual-*": ["alice"]}, tag_protections()
        # Still declared, so still there.
        assert get("/repos/acme/infra/actions/variables/ENV")["data"] == "prod"
  '';
}
