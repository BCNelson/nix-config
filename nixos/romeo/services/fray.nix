# Into the Fray (the intoTheFray flake input: a Rust game server that also
# serves its wasm browser client), public at fray.nel.family behind authentik.
#
# Like boardgames, authentik is the gate: its own forward_single provider
# ("intothefray" in nixos/whiskey/services/authentik/blueprints/arr.yaml)
# admits household, extended_family and service_admins. Unlike boardgames the
# server keeps state -- its own accounts, uploaded maps and resumable games in
# SQLite -- so behind the gate players still register a fray account once.
#
# State lives in level3: losing it only costs accounts and game history, but
# it is worth more than replaceable data. Borg reads level3 as live files, so
# it skips the WAL database and backs up the hourly `.backup` copy instead
# (see ../backups.nix); the ZFS snapshot copies to trove are consistent as is.
{
  config,
  inputs,
  ...
}: let
  host = "fray.nel.family";
  # 8080 (audiobookshelf), 8102-8104 (Silo) and 8105 (boardgames) are taken.
  port = 8106;
  dataDir = "${config.data.dirs.level3}/fray";
  withAuthentik = import ../authentik-forward-auth.nix;
in {
  imports = [inputs.intoTheFray.nixosModules.default];

  services.fray = {
    enable = true;
    inherit port dataDir;
    backup.enable = true;
  };

  # level3 is a ZFS-native mount, which RequiresMountsFor (set by the module)
  # does not order against at boot; without this the server could start first
  # and create a fresh, empty fray.db on the root disk underneath it.
  systemd.services.fray = {
    requires = ["zfs-mount.service"];
    after = ["zfs-mount.service"];
  };
  systemd.services.fray-backup = {
    requires = ["zfs-mount.service"];
    after = ["zfs-mount.service"];
  };

  services.nginx.virtualHosts.${host} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    http2 = true;
    locations = withAuthentik {
      outpostHost = host;
      "/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        # /ws is the game connection: one WebSocket for the whole session
        # (the client pings every 20s, the server drops it after 150s idle),
        # so nginx must not time it out at its 60s default.
        proxyWebsockets = true;
        extraConfig = ''
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };
    };
  };
}
