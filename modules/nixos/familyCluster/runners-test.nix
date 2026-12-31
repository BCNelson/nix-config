# VM test for the family CI runners' boxes (./runner.nix): their egress
# filters, and the general runner's fixed-size disk. Kubernetes is switched
# off, which makes this a one-minute test; deploying through the family
# runner is covered by ./nixos-test.nix.
#
# Run with: nix build .#family-runners-test -L   (needs KVM)
{
  testers,
  dockerTools,
  busybox,
  fam,
}: let
  image = dockerTools.buildLayeredImage {
    name = "fam.local/job";
    tag = "test";
    contents = [busybox];
  };
  web = "${busybox}/bin/httpd -f -h /etc/www -p";
  www.environment.etc."www/index.html".text = "hello";
in
  testers.runNixOSTest {
    name = "family-runners";

    nodes = {
      lan = {
        imports = [www];
        networking.firewall.enable = false;
        systemd.services.web = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${web} [::]:80";
        };
      };

      machine = {
        lib,
        pkgs,
        ...
      }: {
        imports = [./default.nix www];
        virtualisation = {
          memorySize = 2048;
          diskSize = 6144;
          podman.enable = true;
        };
        networking.nftables.enable = true;
        environment.systemPackages = [pkgs.curl];
        environment.etc."runner-secret".text = "0000000000000000000000000000000000000000";

        services.bcnelson.familyCluster = {
          enable = true;
          package = fam;
          domain = "apps.test";
          nodeIP = "192.168.1.2";
          runner = {
            enable = true;
            secretFile = "/etc/runner-secret";
            uuidFile = builtins.toFile "uuid" "00000000-0000-0000-0000-000000000000";
          };
          jobsRunner = {
            enable = true;
            secretFile = "/etc/runner-secret";
            uuidFile = builtins.toFile "uuid" "00000000-0000-0000-0000-000000000000";
            diskSize = "2G";
          };
        };
        systemd.services = {
          k3s.enable = lib.mkForce false;
          # Services on the host: famd's port, the cache proxy's, and one
          # neither runner may reach.
          famd = lib.mkForce {};
          fake-famd = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${web} 8490";
          };
          fake-cache = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${web} 4111";
          };
          host-web = {
            wantedBy = ["multi-user.target"];
            serviceConfig.ExecStart = "${web} 9000";
          };
          # Never gets past the missing Forgejo, and would hold port 4111.
          forgejo-runner-famjobs.wantedBy = lib.mkForce [];
        };
      };
    };

    testScript = {nodes, ...}: let
      lanIP = nodes.lan.networking.primaryIPAddress;
      lanIPv6 = nodes.lan.networking.primaryIPv6Address;
    in ''
      start_all()
      lan.wait_for_unit("web.service")
      for unit in ("fake-famd", "fake-cache", "host-web", "user@1011", "user@1012", "nftables"):
          machine.wait_for_unit(f"{unit}.service")

      # The internet: a public address that is not on the LAN's list, and an
      # IPv6 one reached through a link-local router, as from an ISP.
      lan.succeed("ip addr add 198.51.100.10/24 dev eth1")
      machine.succeed("ip addr add 198.51.100.1/24 dev eth1")
      lan.succeed("ip -6 addr add 2001:db8:ffff::1/128 dev lo")
      router = lan.succeed("ip -6 -o addr show dev eth1 scope link | awk '{print $4}' | cut -d/ -f1").strip()
      machine.succeed(f"ip -6 route add 2001:db8:ffff::/64 via {router} dev eth1")

      INTERNET = ["http://198.51.100.10/", "http://[2001:db8:ffff::1]/"]
      LAN = ["http://${lanIP}/", "http://[${lanIPv6}]/"]

      def curl(user, url):
          who = f"runuser -u {user} -- " if user else ""
          return f"{who}curl -g -sf -m 3 '{url}'"

      with subtest("everything answers without the filter"):
          for url in INTERNET + LAN + [f"http://127.0.0.1:{p}/" for p in (8490, 4111, 9000)]:
              machine.wait_until_succeeds(curl(None, url), timeout=20)

      for user, own, other in (("fam-runner", 8490, 4111), ("fam-jobs", 4111, 8490)):
          with subtest(f"{user}: the internet and its own port, not the LAN or romeo"):
              for url in INTERNET + [f"http://127.0.0.1:{own}/"]:
                  machine.succeed(curl(user, url))
              for url in LAN + [f"http://127.0.0.1:{p}/" for p in (other, 9000)]:
                  machine.fail(curl(user, url))

      with subtest("the general runner's files are on a disk of fixed size"):
          machine.succeed("mountpoint /var/lib/fam-jobs")
          size = int(machine.succeed("df --output=size -B1M /var/lib/fam-jobs | tail -n1"))
          assert size < 2048, size
          machine.fail("runuser -u fam-jobs -- fallocate -l 3G /var/lib/fam-jobs/big")
          machine.succeed("rm -f /var/lib/fam-jobs/big")
          machine.fail("runuser -u fam-jobs -- ls /var/lib/fam-runner")

      with subtest("the same from inside a job's container"):
          podman = "runuser -u fam-jobs -- env XDG_RUNTIME_DIR=/run/user/1012 podman --remote --url unix:///run/user/1012/podman/podman.sock "
          machine.succeed(podman + "load -q -i ${image}")
          # One container for all of them: starting one is the slow part.
          urls = ["http://198.51.100.10/", "http://${lanIP}/"] + [
              f"http://host.containers.internal:{p}/" for p in (4111, 8490, 9000)]
          script = "for u in " + " ".join(urls) + "; do wget -q -T 3 -O /dev/null $u && echo $u; done; true"
          reached = machine.succeed(podman + f"run --rm fam.local/job:test sh -c '{script}'").split()
          assert reached == [urls[0], "http://host.containers.internal:4111/"], reached
          machine.succeed("systemctl start fam-jobs-gc.service")

      with subtest("the general runner's daemon starts, as its own user"):
          user = machine.succeed("systemctl show -p User --value forgejo-runner-famjobs").strip()
          assert user == "fam-jobs", user
          machine.succeed("systemctl stop fake-cache && systemctl start --no-block forgejo-runner-famjobs")
          machine.wait_until_succeeds("journalctl -u forgejo-runner-famjobs | grep -q 'Starting Forgejo Runner'", timeout=30)
          machine.fail("journalctl -u forgejo-runner-famjobs | grep -E 'status=200/CHDIR|invalid configuration'")
    '';
  }
