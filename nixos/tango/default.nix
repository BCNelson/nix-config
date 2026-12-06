# tango: H96 MAX M9 (RK3576) TV box running Plasma Bigscreen.
#
# Board support lives in ../_mixins/hardware/h96-max-m9; the plan, the flashing
# procedure and what was verified on this unit are in docs/h96-max-m9.md.
{ lib, ... }:
let
  cacheKeyFile = ../../secrets/store/romeo/nix_cache_key.pub;
in
{
  imports = [
    ../_mixins/hardware/h96-max-m9
    ../_mixins/roles/tailscale.nix
    ./jellyfin.nix
    ./youtube.nix
    ./disney-plus.nix
    ./home-screen.nix
    ./steamlink.nix
    ./moonlight.nix
  ];

  time.timeZone = "America/Denver";

  # A TV box administered over SSH, like the servers (roles/server sets the same).
  security.sudo.wheelNeedsPassword = false;

  # Updates: romeo builds this host's closure and the box only fetches and
  # switches to it -- the thin clients' pull path (see docs/thin-clients.md),
  # without their role. The kernel is cross-compiled from x86_64, so the box
  # can't build its own system, and with 4 GB RAM / 32 GB eMMC it shouldn't
  # evaluate one either. romeo lists it in nixos/romeo/services/thinClientBuilder.nix.
  services.bcnelson.thinClient = {
    enable = true;
    cachePublicKey = lib.fileContents cacheKeyFile;
  };
  services.bcnelson.autoUpdate.enable = lib.mkForce false;

  # thinClient sets max-jobs = 0. home-manager's default activation realises a
  # user-environment derivation locally, which can't be substituted, so route
  # home.path through the system closure instead (as mkHome does for thin
  # clients).
  home-manager.useUserPackages = lib.mkForce true;

  services.bcnelson.generationRetention.olderThanDays = 3;
}
