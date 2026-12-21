# VM test: Silo and the patched HolyArrs on one machine, as on romeo, with
# the real modules (modules/nixos/silo.nix, holyarrs.nix) and the request
# plugin installed by silo-provision.
#
# Covers: HolyArrs making the owner key Silo's integration uses;
# silo-provision minting its own admin key, uploading and configuring the
# plugin, and declaring the request integration with HolyArrs' key; Silo
# calling the plugin and the plugin calling HolyArrs with that key (the
# integration's options come from HolyArrs' ask settings); the patch being
# live (an owner key may name a person, others may not); and a second
# provisioning run changing nothing.
#
# Not covered: asking in a person's name end to end, which needs one OIDC
# provider signing people in to both apps. The plugin's and the patch's own
# tests cover that, each against a fake of the other side.
#
# Run with: nix build .#silo-requests-holyarrs-test -L   (needs KVM)
{
  testers,
  holyarrs,
  silo-server,
  silo-requests-holyarrs,
}:
testers.runNixOSTest {
  name = "silo-requests-holyarrs";

  nodes.machine =
    { config, lib, pkgs, ... }:
    {
      imports = [
        ../../modules/nixos/silo.nix
        ../../modules/nixos/holyarrs.nix
      ];
      virtualisation.memorySize = 4096;
      virtualisation.cores = 2;
      virtualisation.diskSize = 4096;

      services.holyarrs = {
        enable = true;
        package = holyarrs;
        owner = {
          name = "owner";
          passwordFile = pkgs.writeText "holyarrs-owner" "a long test passphrase";
        };
        apiKeys.silo-requests.scopes = [ "all" ];
      };

      services.silo = {
        enable = true;
        package = silo-server;
        port = 8102;
        provision = {
          email = "silo@example.test";
          apiKeys = [ "requests-holyarrs" ];
          uploadedPlugins."bcnelson.requests.holyarrs" = {
            file = lib.getExe silo-requests-holyarrs;
            inherit (silo-requests-holyarrs) version;
            config.silo = {
              silo_url = "http://127.0.0.1:8102";
              api_key.siloApiKey = "requests-holyarrs";
              oidc_issuer = "https://auth.example.test/application/o/silo/";
            };
          };
          requestSettings = {
            requests_enabled = true;
            global_auto_approval_enabled = false;
          };
          requestIntegrations.HolyArrs = {
            plugin = "bcnelson.requests.holyarrs";
            capability = "holyarrs";
            baseUrl = "http://127.0.0.1:${toString config.services.holyarrs.port}";
            apiKeyFile = "${config.services.holyarrs.dataDir}/api-keys/silo-requests";
            config = {
              supports_4k = false;
              unlinked = "fail";
            };
          };
        };
      };
      systemd.services.silo-provision.after = [ "holyarrs-provision.service" ];

      environment.systemPackages = [ pkgs.curl pkgs.jq ];
    };

  testScript = ''
    import json

    def provisioned():
        # silo-provision is a oneshot without RemainAfterExit: wait for a run
        # that has ended, then require that it succeeded.
        machine.wait_until_succeeds(
            "test $(systemctl show -P ExecMainExitTimestampMonotonic silo-provision.service) != 0"
            " && systemctl show -P ActiveState silo-provision.service | grep -qxE 'inactive|failed'",
            timeout=600,
        )
        machine.succeed("test $(systemctl show -P Result silo-provision.service) = success")

    machine.wait_for_unit("holyarrs.service")
    machine.wait_until_succeeds("test -s /var/lib/holyarrs/api-keys/silo-requests", timeout=300)
    hkey = machine.succeed("cat /var/lib/holyarrs/api-keys/silo-requests").strip()
    port = 6262  # services.holyarrs.port's default

    machine.wait_for_unit("silo.service")
    provisioned()
    plog = machine.succeed("journalctl -u silo-provision.service -o cat")
    print(plog)
    assert "FAILED" not in plog, plog
    for line in ["made API key requests-holyarrs", "uploaded plugin bcnelson.requests.holyarrs",
                 "set plugin bcnelson.requests.holyarrs config silo", "added request integration HolyArrs"]:
        assert line in plog, line

    pw = machine.succeed("cat /var/lib/silo/provision/owner-password").strip()
    tok = json.loads(machine.succeed(
        "curl -fsS -H 'content-type: application/json' http://127.0.0.1:8102/api/v2/auth/login "
        f"-d '{json.dumps({'username': 'nixos-provision', 'password': pw})}'"))["access_token"]
    def silo(method, path, body=None):
        data = f"-d '{json.dumps(body)}' -H 'content-type: application/json'" if body is not None else ""
        return json.loads(machine.succeed(
            f"curl -fsS -X {method} -H 'Authorization: Bearer {tok}' {data} http://127.0.0.1:8102/api/v2{path}") or "null")

    with subtest("keys, plugin and integration"):
        keys = [k["label"] for k in silo("GET", "/admin/api-keys")["items"]]
        assert "nixos: requests-holyarrs" in keys, keys
        inst = [i for i in silo("GET", "/admin/plugins/installations")["items"] if i["plugin_id"] == "bcnelson.requests.holyarrs"]
        assert len(inst) == 1 and inst[0]["enabled"] and inst[0]["version"] == "${silo-requests-holyarrs.version}", inst
        ints = [i for i in silo("GET", "/admin/request-integrations")["items"] if i["name"] == "HolyArrs"]
        assert len(ints) == 1 and ints[0]["has_api_key"] and ints[0]["plugin_config"]["unlinked"] == "fail", ints
        rs = silo("GET", "/admin/request-settings")
        assert rs["requests_enabled"] and not rs["global_auto_approval_enabled"] and rs["global_max_requests"] == 5, rs

    with subtest("Silo reaches HolyArrs through the plugin"):
        # Options come from the plugin, which reads HolyArrs' ask settings
        # with the integration's key.
        opts = silo("POST", f"/admin/request-integrations/{ints[0]['id']}/options", {})
        print(opts)
        assert "standard" in json.dumps(opts), opts

    with subtest("the HolyArrs patch is live"):
        def ask(key, hdr):
            return machine.succeed(
                f"curl -s -w ' %{{http_code}}' -H 'X-Api-Key: {key}' -H '{hdr}' -H 'content-type: application/json' "
                f"-d '{{\"id\":\"tmdb:604\"}}' http://127.0.0.1:{port}/api/v1/asks")
        out = ask(hkey, "X-Holyarrs-For-Oidc-Subject: uuid-ana")
        assert out.endswith(" 403") and "OIDC sign-in is not enabled" in out, out
        out = ask(hkey, "X-Holyarrs-For-Silo-User: 7")
        assert out.endswith(" 403") and "no HolyArrs account" in out, out
        out = machine.succeed(
            f"curl -s -w ' %{{http_code}}' -X PUT -H 'X-Api-Key: {hkey}' -H 'content-type: application/json' "
            f"-d '{{\"name\":\"ana\"}}' http://127.0.0.1:{port}/api/v1/users/oidc:uuid-ana")
        assert out.endswith(" 409") and "OIDC sign-in is not enabled" in out, out

    with subtest("provisioning again changes nothing"):
        cursor = machine.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        machine.succeed("systemctl start silo-provision.service")
        machine.succeed("test $(systemctl show -P Result silo-provision.service) = success")
        plog = machine.succeed(f"journalctl -u silo-provision.service -o cat --after-cursor='{cursor}'")
        print(plog)
        for word in ["made API key", "uploaded plugin", "set plugin", "added request", "changed request", "changed request settings", "FAILED"]:
            assert word not in plog, (word, plog)
  '';
}
