# recast: encodes the library to AV1 and ends torrents by seed policy
# (../../../pkgs/recast/README.md). What may shrink further is chosen in Silo,
# not here: the tag `shrink` on a movie, `keep` to leave a title alone.
{ config, ... }:
{
  services.recast = {
    enable = true;
    # First only a report: `recast status` on romeo.
    dryRun = true;
    mediaDir = "${config.data.dirs.level6}/media";
    # level4: its history (what was encoded from what) is backed up.
    stateDir = "${config.data.dirs.level4}/recast";
    # Transmission's old folder: unseeded, but it hardlinks much of the
    # library, so encoding those files saves nothing until it is gone.
    staleDirs = [ "torrents" ];
    qbittorrent.url = "http://${config.vpnNamespaces.wg.namespaceAddress}:${toString config.nixarr.qbittorrent.qui.internalPort}";
    holyarrs = {
      url = "http://127.0.0.1:${toString config.services.holyarrs.port}";
      keyFile = "${config.services.holyarrs.dataDir}/api-keys/recast";
    };
    silo = {
      url = "http://127.0.0.1:${toString config.services.silo.port}";
      keyFile = "/var/lib/silo/provision/api-keys/recast";
    };
  };
  services.holyarrs.apiKeys.recast.scopes = [ "all" ];
  services.silo.provision = {
    apiKeys = [ "recast" ];
    # Silo shows a title's tags only to a profile, and the key's account (the
    # owner silo-provision made, which nobody signs in to) had none.
    profiles.nixos-provision.recast = { };
  };

  systemd.services.recast = {
    # Both apps make their keys on start. The media folder is a ZFS-native
    # mount, which RequiresMountsFor alone doesn't wait for.
    after = [ "zfs-mount.service" "holyarrs-provision.service" "silo-provision.service" ];
    requires = [ "zfs-mount.service" ];
  };

  services.bcnelson.checks.recast = {
    description = "recast is looking at the library and its encodes work";
    interval = "15m";
    script = ''
      /run/current-system/sw/bin/recast metrics >> "$CHECK_METRICS"
    '';
    alert = {
      for = "2h";
      severity = "warning";
      summary = "recast isn't working through the library";
      description = "`recast status` on romeo says what failed.";
    };
  };
}
