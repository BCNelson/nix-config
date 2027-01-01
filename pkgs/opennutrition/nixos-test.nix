# End-to-end VM test for openNutrition: modules/nixos/opennutrition.nix on a real
# PostgreSQL, signing in through nginx against a stub OpenID Connect provider.
#
# The flow's refusals (wrong nonce, audience, replay...) are covered by the
# integration tests inside oidc.patch. This covers what only shows up assembled:
# socket auth, migrations, the bundled importer, the sandbox, and nginx.
#
# Run with: nix build .#opennutrition-test -L   (needs KVM)
{
  lib,
  testers,
  python3,
  writeText,
  opennutrition,
}:
let
  host = "nutrition.test";
  issuer = "http://idp.test:9999/";
  clientSecret = "test-client-secret";

  # Checks the client secret, PKCE and the redirect URI, and echoes the nonce.
  idpScript = writeText "opennutrition-test-idp.py" ''
    import base64, hashlib, json, time
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from urllib.parse import parse_qsl, urlencode, urlparse

    ISSUER = "${issuer}"
    codes = {}

    def b64u(raw):
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()

    class Handler(BaseHTTPRequestHandler):
        def reply(self, code, obj):
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(obj).encode())

        def do_GET(self):
            url = urlparse(self.path)
            if url.path == "/.well-known/openid-configuration":
                return self.reply(200, {
                    "issuer": ISSUER,
                    "authorization_endpoint": ISSUER + "authorize",
                    "token_endpoint": ISSUER + "token",
                })
            q = dict(parse_qsl(url.query))
            codes["c"] = q
            self.send_response(302)
            self.send_header("Location", q["redirect_uri"] + "?" + urlencode({"code": "c", "state": q["state"]}))
            self.end_headers()

        def do_POST(self):
            form = dict(parse_qsl(self.rfile.read(int(self.headers["Content-Length"])).decode()))
            q = codes.pop(form["code"], None)
            if not q or form["client_secret"] != "${clientSecret}" \
                    or form["redirect_uri"] != q["redirect_uri"] \
                    or b64u(hashlib.sha256(form["code_verifier"].encode()).digest()) != q["code_challenge"]:
                return self.reply(400, {"error": "invalid_grant"})
            claims = {
                "iss": ISSUER, "aud": q["client_id"], "sub": "subject-1", "nonce": q["nonce"],
                "exp": int(time.time()) + 300, "name": "Test User", "email": "test@example.com",
                "groups": open("/run/idp-groups").read().split(),
            }
            self.reply(200, {"id_token": ".".join([b64u(b"{}"), b64u(json.dumps(claims).encode()), "sig"])})

    HTTPServer(("0.0.0.0", 9999), Handler).serve_forever()
  '';

  # Two foods in FoodData Central's format, to drive the bundled importer.
  foods = writeText "test_foods_2026-01.json" (builtins.toJSON {
    SRLegacyFoods = map (n: {
      fdcId = 900000 + n;
      dataType = "SR Legacy";
      description = "Zzyzx testfood ${toString n}";
      foodCategory.description = "Snacks";
      foodNutrients = [
        {
          nutrient = {
            id = 1008;
            number = "208";
            name = "Energy";
            unitName = "kcal";
          };
          amount = 123;
        }
      ];
    }) [1 2];
  });
in
testers.runNixOSTest {
  name = "opennutrition";

  nodes.machine = {pkgs, ...}: {
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    networking.hosts."127.0.0.1" = [host "idp.test"];

    imports = [../../modules/nixos/opennutrition.nix];

    # romeo's major version.
    services.postgresql.package = pkgs.postgresql_18;

    services.bcnelson.opennutrition = {
      enable = true;
      inherit host;
      package = opennutrition;
      foods = ["${foods}"];
      useACME = false;
      uploadDir = "/var/lib/opennutrition";
      environmentFile = "/etc/opennutrition-secret.env";
      oidc = {
        inherit issuer;
        name = "TestIdP";
        adminGroups = ["service_admins"];
      };
    };

    environment.etc."opennutrition-secret.env".text = "OIDC_CLIENT_SECRET=${clientSecret}\n";

    systemd.services.test-idp = {
      wantedBy = ["multi-user.target"];
      preStart = "echo 'household service_admins' > /run/idp-groups";
      serviceConfig.ExecStart = "${lib.getExe python3} ${idpScript}";
    };
  };

  testScript = ''
    import json

    base = "http://${host}"
    machine.wait_for_unit("test-idp.service")
    machine.wait_for_unit("opennutrition.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(9999)

    def sign_in(jar):
        machine.succeed(f"curl -sSf -L -c {jar} -b {jar} {base}/api/v1/auth/oidc/start -o /tmp/landed")
        return json.loads(machine.succeed(f"curl -sSf -b {jar} {base}/api/v1/me"))["user"]

    def status(*args):
        return machine.succeed(f"curl -sS -o /dev/null -w '%{{http_code}}' {' '.join(args)}").strip()

    with subtest("only nginx can reach the server"):
        listeners = [l for l in machine.succeed("ss -ltnH").splitlines() if ":3112" in l]
        assert listeners and all("127.0.0.1:3112" in l for l in listeners), listeners

    with subtest("signed-out visitors are sent to the sign-in page on the public name"):
        where = machine.succeed(f"curl -sS -L -o /dev/null -w '%{{http_code}} %{{url_effective}}' {base}/stats")
        assert where.startswith(f"200 {base}/login"), where

    with subtest("nobody can make a local account, not even the first one"):
        cfg = json.loads(machine.succeed(f"curl -sSf {base}/api/v1/auth/config"))
        assert cfg == {"login": True, "registration": "closed", "first": False, "sso": "TestIdP"}, cfg
        body = json.dumps({"email": "a@example.com", "password": "long enough password", "displayName": "A"})
        for path in ["register", "passkey/register/options"]:
            code = status("-H 'Content-Type: application/json'", f"-d '{body}'", f"{base}/api/v1/auth/{path}")
            assert code == "403", f"{path}: {code}"

    with subtest("signing in makes an account once, with the role from the groups"):
        first = sign_in("/tmp/a")
        assert (first["displayName"], first["role"]) == ("Test User", "admin"), first
        machine.succeed("echo household > /run/idp-groups")
        again = sign_in("/tmp/b")
        assert (again["id"], again["role"]) == (first["id"], "user"), again
        assert status(f"{base}/api/v1/me") == "401"

    with subtest("the phone app is signed in from the browser, by the number"):
        app = json.loads(machine.succeed(f"curl -sSf -X POST {base}/api/v1/auth/oidc/app"))
        # The browser: no cookies shared with the app.
        page = machine.succeed(f"curl -sSf -L '{app['url']}'")
        confirm = page.split('name="confirm" value="')[1].split('"')[0]
        redeem = f"curl -sSf -c /tmp/app -H 'Content-Type: application/json' -d '{json.dumps({'secret': app['secret']})}' {base}/api/v1/auth/oidc/app/redeem"
        assert json.loads(machine.succeed(redeem)) == {"done": False}
        machine.succeed(f"curl -sSf -H 'Origin: {base}' -d 'confirm={confirm}&number={app['number']}' {base}/api/v1/auth/oidc/app/confirm")
        assert json.loads(machine.succeed(redeem))["done"]
        me = json.loads(machine.succeed(f"curl -sSf -b /tmp/app {base}/api/v1/me"))["user"]
        assert me["id"] == first["id"], me

    with subtest("the food databases are loaded, once"):
        machine.wait_until_succeeds("test -s /var/lib/opennutrition-import/loaded", timeout=120)
        found = machine.succeed(f"curl -sSf -b /tmp/b '{base}/api/v1/foods?q=zzyzx'")
        assert "Zzyzx testfood 1" in found, found
        machine.succeed("systemctl restart opennutrition-import-foods.service")
        machine.wait_until_succeeds("journalctl -u opennutrition-import-foods | grep -q 'already loaded'", timeout=30)

    with subtest("the image library loads"):
        # sharp is a prebuilt binary from npm; it is first needed when somebody
        # uploads a photo, so a library it cannot find would go unnoticed here.
        machine.succeed("cd ${opennutrition}/share/opennutrition && $(grep -o '/nix/store[^ ]*/bin/node' ../../bin/opennutrition | head -1) -e \"require('sharp')({create:{width:9,height:9,channels:3,background:'red'}}).jpeg().toBuffer().then(b=>process.exit(b.length?0:1))\"")

    with subtest("sessions and data survive a restart"):
        machine.succeed("systemctl restart opennutrition.service")
        me = json.loads(machine.succeed(f"curl -sSf -b /tmp/b {base}/api/v1/me"))["user"]
        assert me["id"] == first["id"], me

    with subtest("it ran without errors, and the sandbox is intact"):
        journal = machine.succeed("journalctl -u opennutrition -o cat")
        print(journal)
        for bad in ["EROFS", "EACCES", "EPERM", "ENOENT", "Error:"]:
            assert bad not in journal, f"{bad} in the log"
        out = machine.succeed("systemd-analyze security opennutrition.service | tail -1")
        exposure = float(out.split("service:")[1].split()[0])
        assert exposure <= 2.5, out
  '';
}
