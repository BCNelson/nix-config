{ config, lib, ... }: {
  imports =
    [
      ../_mixins/roles/tailscale.nix
      ../_mixins/roles/server
      ../_mixins/roles/server/nginx.nix
      ../_mixins/roles/crowdsec
      ./backup.nix
      ./postgresql.nix
      ./remote-builds.nix
      ./services/cadence.nix
      ./services/forgejo.nix
      ./services/git-pages.nix
      ./services/grafana.nix
      ./services/grafana-mcp.nix
      ./services/healthchecks.nix
      ./services/vaultwarden.nix
      ./services/authentik.nix
      ./services/crowdsec-authentik.nix
      ./services/monitoring.nix
      ./services/alerting.nix
    ];

  networking.firewall.allowedTCPPorts = [ 80 443 ];

  # The nixpkgs nginx module runs gixy over the generated config at build time,
  # and since the flake.lock bump it fails the nginx.conf derivation (and so the
  # whole toplevel) on two deliberate patterns here: authentik.nix's
  # /outpost.goauthentik.io sets its own proxy_set_header lines (it must, to
  # pass X-Forwarded-Host through; proxy_set_header_redefinition), and
  # forgejo.nix turns away Meta's crawler with an `if` on the User-Agent
  # (if_is_evil). Setting `skips` replaces nixpkgs' defaults, so they are
  # repeated first.
  services.nginx.checkConfig.skips = [
    "default_server_flag"
    "try_files_is_evil_too"
    "proxy_buffering_off"
    "ssl_ecdh_curve"
    "if_is_evil"
    "proxy_set_header_redefinition"
  ];

  # whiskey holds the shared CrowdSec ban list (roles/crowdsec); romeo's engine
  # and firewall bouncer report to it over the tailnet.
  services.bcnelson.crowdsec = {
    central = true;
    remotes = [ "romeo-2" ];
  };

  # whiskey's sshd faces the internet (port 22 stays open for Forgejo's git
  # over ssh, which is key-only) and was taking ~6k password guesses a day,
  # some at bcnelson, who has a password and passwordless sudo. Nobody logs
  # in with one: bcnelson comes in over Tailscale SSH, which never reaches
  # sshd, and has no authorized_keys here. Keys only; the OVH console is the
  # break-glass if the tailnet is ever down.
  services.openssh.settings = {
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
  };

  # foreman's vhost on romeo answers the LAN and the tailnet only, and public
  # DNS sends *.h.b to the home IP, where nginx sees whiskey's public address
  # and refuses it. Alertmanager and Cadence post their webhooks to foreman,
  # so whiskey goes the tailnet way (romeo's tailnet IPv4, as in main.tf and
  # tailscale-acl.hujson; the ACL lets whiskey reach romeo:443). Forgejo's
  # fetch of foreman's issuer discovery takes the same route.
  networking.hosts."100.76.49.168" = [ "foreman.h.b.nel.family" ];

  # whiskey runs zero OCI containers (every oci-containers.* lives on romeo),
  # but the shared server role unconditionally pulls in roles/docker.nix. Force
  # docker off here so we don't run dockerd+containerd (and their socket) for
  # nothing. The Alloy docker log-scraping in services/monitoring.nix is dropped
  # in lockstep, since it depended on the docker socket and the `docker` group.
  virtualisation.docker.enable = lib.mkForce false;
  # roles/docker.nix sets systemd.services.docker.serviceConfig unconditionally,
  # which otherwise leaves a dead, ExecStart-less docker.service behind once the
  # docker module is disabled. Mask it so no vestigial unit lingers.
  systemd.services.docker.enable = lib.mkForce false;

  zramSwap.enable = true;

  # Disk-backed swap as a backstop beneath zram. zram has priority 5, so the
  # kernel fills compressed-RAM swap first and only spills to this file under
  # real memory pressure. NixOS creates /swapfile on the ext4 root at activation.
  swapDevices = [{
    device = "/swapfile";
    size = 8192; # MiB = 8 GiB
  }];

  # Tiny disk (78G) + hourly auto-update rebuilds were piling up 30+ system
  # generations (~69G of /nix). Keep only the current generation plus one
  # rollback (plus the booted generation, which generationRetention always
  # keeps), then let the daily GC reap the now-unreferenced paths. Other
  # profiles get no age-based expiry here, as before.
  services.bcnelson.generationRetention = {
    keep = 2;
    olderThanDays = null;
  };

  # journald's default cap is 10% of the filesystem up to 4G, and whiskey sat at
  # the full 4G. Alloy already ships this journal into Loki (30 days, on this
  # same disk), so the local copy only needs to cover Loki being down.
  services.journald.settings.Journal.SystemMaxUse = "1G";

  # whiskey is a headless server, not a dev box: it has no nix-direnv shells to
  # protect, so it doesn't need build-time deps kept rooted. common.nix enables
  # these (helpful on workstations); here they pinned ~64k .drv + their outputs
  # (the authentik-from-source toolchain), which `nix-collect-garbage -d` can't
  # reclaim. Dropping them lets GC collect the build closure.
  nix.settings.keep-outputs = lib.mkForce false;
  nix.settings.keep-derivations = lib.mkForce false;

  # home-manager writes a new user-profile generation on every system rebuild,
  # into bcnelson's home (~/.local/state/nix/profiles) where the root-run
  # nix-gc can't reach it — so they pile up (138 and counting). Prune them as
  # the user: nix-collect-garbage auto-discovers the user's profiles and -d
  # keeps only the current generation of each. Runs as a system service (not
  # systemd.user) so it works on this headless box without login/linger.
  systemd.services.prune-user-generations = {
    description = "Expire old home-manager/user generations for bcnelson";
    requiredBy = [ "nix-gc.service" ];
    before = [ "nix-gc.service" ];
    environment.HOME = "/home/bcnelson";
    serviceConfig = {
      Type = "oneshot";
      User = "bcnelson";
    };
    script = "${config.nix.package}/bin/nix-collect-garbage -d";
  };

  # Keep bcnelson's user manager (and /run/user/1000/bus) up permanently.
  # Otherwise it only exists while an ssh session is open, and when a switch
  # reloads dbus-broker the "reloading user units" step races the user bus and
  # fails (exit 4, "Failed to open dbus connection"), failing auto-update.
  users.users.bcnelson.linger = true;

  networking.hostId = "9a637b7f";

  age.secrets.ntfy_topic.rekeyFile = ../../secrets/store/ntfy_topic.age;
  age.secrets.ntfy_refresh_topic.rekeyFile = ../../secrets/store/ntfy_autoUpdate_topic.age;

  services.bcnelson.autoUpdate = {
    enable = true;
    path = "/config";
    reboot = true;
    refreshInterval = "1h";
    ntfy = {
      enable = true;
      topicFile = config.age.secrets.ntfy_topic.path;
    };
    ntfy-refresh = {
      enable = true;
      topicFile = config.age.secrets.ntfy_refresh_topic.path;
    };
    healthCheck = {
      enable = true;
      url = "https://health.b.nel.family";
      uuidFile = config.age.secrets.cadence_check_auto_update_whiskey.path;
    };
  };
}
