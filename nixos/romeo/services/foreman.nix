# Foreman workflow engine (pkgs/foreman, module modules/nixos/foreman.nix).
# M0: API server only, LAN/tailnet vhost, no auth yet -- see DESIGN.md.
{config, ...}: {
  services.bcnelson.foreman = {
    enable = true;
    host = "foreman.h.b.nel.family";
    # The cluster's own dataset is excluded from borg; per-app dumps in level2
    # are what gets backed up (same as linkwarden, tendant, gotosocial).
    backup.dir = "${config.data.dirs.level2}/foreman/db-dumps";
  };
}
