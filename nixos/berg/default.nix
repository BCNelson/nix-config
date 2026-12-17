{ config, ... }:
{
  imports = [
    ../_mixins/roles/tailscale.nix
    # Ships the journal to Loki (host="berg-1"). Without it a missed
    # auto-update check-in is undiagnosable: a failed build, a host that is
    # down, a pending reboot and exhausted retries all look the same from
    # Cadence. The auto-update failure ping already carries the log tail;
    # this covers the cases where no ping is sent at all.
    ../_mixins/roles/server/monitoring.nix
  ];

  age.secrets.cadence_check_auto_update_berg.rekeyFile =
    ../../secrets/store/cadence/checks/auto-update-berg.age;

  # Automatic updates
  services.bcnelson.autoUpdate = {
    enable = true;
    path = "/config";
    reboot = true;  # Ensure updates are fully applied
    refreshInterval = "24h";  # Daily updates
    healthCheck = {
      enable = true;
      url = "https://health.b.nel.family";
      uuidFile = config.age.secrets.cadence_check_auto_update_berg.path;
    };
  };

  # Hide my user from the login screen it will still be accessible via the other users section
  services.displayManager.sddm.settings = {
    Users = {
      HideUsers = "bcnelson";
    };
  };

  time.timeZone = "America/Los_Angeles";

  # Enable automatic garbage collection
  nix = {
    settings = {
      auto-optimise-store = true;
    };
    gc = {
      automatic = true;
      dates = "weekly";
    };
  };
  services.bcnelson.generationRetention.olderThanDays = 30;

  # Enable zram swap for better performance on limited RAM
  zramSwap.enable = true;
}