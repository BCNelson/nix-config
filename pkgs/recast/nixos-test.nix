# VM test: recast under its real module (modules/nixos/recast.nix) next to a
# real qBittorrent, with HolyArrs and Silo faked (./fake-apps.py).
#
# Covers what `go test` can't: the unit's sandbox and its group rights over
# files qBittorrent owns, and qBittorrent's real API: seeding data unharmed by
# a swap (by its own recheck), and a torrent deleted once the rule says so and
# not before.
#
# Run with: nix build .#recast-test -L   (needs KVM)
{
  testers,
  recast,
}:
testers.runNixOSTest {
  name = "recast";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ../../modules/nixos/recast.nix ];
      virtualisation.memorySize = 4096;
      virtualisation.cores = 4;
      virtualisation.diskSize = 4096;
      # As on romeo (and the default): linking a file needs write access to it.
      boot.kernel.sysctl."fs.protected_hardlinks" = 1;

      users.groups.media = { };
      users.users.holy = {
        isSystemUser = true;
        group = "media";
      };
      systemd.tmpfiles.rules = [
        "d /media 2775 root media -"
        "d /media/movies 2775 holy media -"
        "d /media/dl 2775 qbittorrent media -"
      ];

      services.qbittorrent = {
        enable = true;
        group = "media";
        webuiPort = 8085;
        serverConfig = {
          LegalNotice.Accepted = true;
          Preferences.WebUI.LocalHostAuth = false;
        };
      };
      systemd.services.qbittorrent.serviceConfig.UMask = lib.mkForce "0002";

      systemd.services.fake-apps = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${./fake-apps.py}";
      };

      services.recast = {
        enable = true;
        package = recast;
        dryRun = lib.mkDefault true;
        mediaDir = "/media";
        libraries = [ "movies" ];
        pollSeconds = 2;
        settleMinutes = 0;
        minFreeBytes = 0;
        profiles.normal = {
          preset = 10;
          crf = 35;
          minVmaf = 50;
        };
        qbittorrent.url = "http://127.0.0.1:8085";
        holyarrs = {
          url = "http://127.0.0.1:9000";
          keyFile = pkgs.writeText "key" "k";
        };
        silo = {
          url = "http://127.0.0.1:9000";
          keyFile = pkgs.writeText "key" "k";
        };
      };
      specialisation.live.configuration.services.recast.dryRun = false;
      # Everything qualifies: ratio 0 would need a day otherwise.
      specialisation.over.configuration.services.recast = {
        dryRun = false;
        seeding.private = lib.mkForce {
          requiredRatio = 1;
          requiredDays = 0.00001;
          goalRatio = 2;
          timeoutDays = 0.00001;
        };
      };

      environment.systemPackages = [ pkgs.ffmpeg-full pkgs.mktorrent pkgs.curl pkgs.jq ];
    };

  testScript = ''
    import json

    QB = "http://127.0.0.1:8085/api/v2"
    ORIG = "/media/originals/movies/a {edition-Original}.mkv"

    def torrents():
        return json.loads(machine.succeed(f"curl -fsS {QB}/torrents/info"))

    def status():
        return json.loads(machine.succeed("curl -fsS http://127.0.0.1:8127/status"))

    def switch(name):
        machine.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test >&2")
        machine.wait_for_open_port(8127)

    machine.wait_for_open_port(8085)
    machine.wait_for_open_port(9000)
    machine.succeed(
        # Over the 50 MB that tells a film from a sample.
        "ffmpeg -v error -f lavfi -i testsrc2=s=1280x720:r=24:d=12 -f lavfi -i sine=d=12"
        " -vf noise=alls=30:allf=t -c:v libx264 -preset ultrafast -b:v 60M -minrate 60M -maxrate 60M -bufsize 10M"
        " -x264-params nal-hrd=cbr -c:a aac /tmp/a.mkv",
        "test $(stat -c %s /tmp/a.mkv) -gt 52428800",
        "install -o qbittorrent -g media -m 664 /tmp/a.mkv /media/dl/a.mkv",
        "runuser -u holy -- ln /media/dl/a.mkv /media/movies/a.mkv",
        "mktorrent -p -a http://127.0.0.1:1/announce -o /tmp/a.torrent /media/dl/a.mkv",
        f"curl -fsS -F torrents=@/tmp/a.torrent -F savepath=/media/dl -F category=holyarrs {QB}/torrents/add",
    )
    machine.wait_until_succeeds(f"curl -fsS {QB}/torrents/info | jq -e '.[0].progress == 1 and .[0].private == true'")
    before = machine.succeed("sha256sum < /media/dl/a.mkv")

    with subtest("dry run only reports"):
        machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8127/status | jq -e '.queue | length == 1'")
        print(machine.succeed("recast status"))
        machine.succeed("recast metrics | grep -q '^recast_queue_files 1$'")
        machine.sleep(5)
        machine.succeed("test $(stat -c %i /media/dl/a.mkv) = $(stat -c %i /media/movies/a.mkv)")
        machine.fail("test -e /media/originals", "test -e /media/.recast")

    with subtest("encode and swap"):
        switch("live")
        machine.wait_until_succeeds(f"test -e '{ORIG}' && ffprobe -v error -show_streams /media/movies/a.mkv | grep -q codec_name=av1", timeout=300)
        assert machine.succeed("sha256sum < /media/dl/a.mkv") == before
        assert machine.succeed(f"sha256sum < '{ORIG}'") == before
        machine.succeed("test $(stat -c %G:%a /media/movies/a.mkv) = media:664")
        h = torrents()[0]["hash"]
        machine.succeed(f"curl -fsS -d hashes={h} {QB}/torrents/recheck")
        machine.sleep(5)
        machine.wait_until_succeeds(f"curl -fsS {QB}/torrents/info | jq -e '.[0].progress == 1 and (.[0].state | startswith(\"checking\") | not)'")

    with subtest("nothing goes below the required level"):
        machine.sleep(6)
        assert len(torrents()) == 1
        assert not status()["torrents"][0]["delete"]
        assert status()["queue"] is None or status()["queue"] == []

    with subtest("seeding over"):
        switch("over")
        machine.wait_until_succeeds(f"curl -fsS {QB}/torrents/info | jq -e 'length == 0'", timeout=60)
        machine.wait_until_fails("test -e /media/dl/a.mkv", timeout=60)
        machine.wait_until_fails(f"test -e '{ORIG}'", timeout=60)
        machine.succeed("ffmpeg -v error -xerror -i /media/movies/a.mkv -f null -")
  '';
}
