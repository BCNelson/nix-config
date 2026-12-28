{ config, lib, pkgs, ... }:

let

  cfg = config.services.bcnelson.autoUpdate;
  autoUpdateScript = pkgs.writeShellApplication {
    name = "auto-update";
    runtimeInputs = with pkgs; [
      git
      gnupg
      git-crypt
      coreutils
      just
      bash
      nix
      nixos-rebuild
      systemd
      curl
      hostname
      libnotify
      openssh
      sudo
    ];
    text = builtins.readFile ./auto-update.sh;
  };

  ntfy-refresh-client = pkgs.writeShellApplication {
    name = "ntfy-refresh-client";
    runtimeInputs = with pkgs; [ bash ntfy-sh systemd ];
    text = builtins.readFile ./ntfy-refresh-client.sh;
  };

in
{
  options = {
    services.bcnelson.autoUpdate = {
      enable = lib.mkEnableOption "Enable autostarting of applications";
      path = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to the git repository";
      };
      remotes = {
        primary = lib.mkOption {
          type = lib.types.str;
          default = "https://git.bcnelson.dev/bcnelson/nix-config.git";
          description = ''
            Fetch URL for the `origin` remote. The script rewrites origin's
            fetch URL to this on every run (push URL is left alone), so
            changing it migrates every checkout on its next update.
          '';
        };
        fallback = lib.mkOption {
          type = lib.types.str;
          default = "https://github.com/BCNelson/nix-config.git";
          description = ''
            Fetch URL for the `github` remote, used only when fetching from
            the primary fails (e.g. Forgejo on whiskey is down).
          '';
        };
      };
      healthCheck = {
        enable = lib.mkEnableOption "Enable health check";
        url = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Health check URL";
        };
        uuidFile = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Health check configuration";
        };
      };
      ntfy = {
        enable = lib.mkEnableOption "Enable ntfy";
        topicFile = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Ntfy topic";
        };
      };
      ntfy-refresh = {
        enable = lib.mkEnableOption "Enable ntfy pushed based refresh";
        topicFile = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Ntfy topic";
        };
      };
      reboot = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Reboot after update";
      };
      refreshInterval = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = "Refresh interval";
      };
      maxRetries = lib.mkOption {
        type = lib.types.int;
        default = 3;
        description = "Number of rebuild attempts per commit before giving up (still reports failure to health checks after).";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "root";
        description = "User to run the service as";
      };
    };
  };

  config = lib.mkIf cfg.enable {

    assertions = [
      {
        assertion = !cfg.healthCheck.enable || cfg.healthCheck.url != "";
        message = "Health check URL must be set if health check is enabled";
      }
      {
        assertion = !cfg.healthCheck.enable || cfg.healthCheck.uuidFile != "";
        message = "Health check UUID must be set if health check is enabled";
      }
      {
        assertion = !cfg.ntfy.enable || cfg.ntfy.topicFile != "";
        message = "Ntfy topic must be set if ntfy is enabled";
      }
      {
        assertion = cfg.path != null && cfg.path != "";
        message = "Path must be set";
      }
    ];

    systemd.slices.system-autoupdate = {
      enable = true;
      wantedBy = [ "system.slice" ];
      sliceConfig = {
        CPUAccounting = true;
        # Yield to everything else by weight (services run at the default
        # 100) while free to use an idle machine. No CPUQuota: systemd counts
        # it per core, so the old "95%" held every rebuild, all builders
        # combined, to 0.95 of ONE CPU -- 3% of romeo's 32 cores. An oscar-os
        # bump (three Gradle app builds) sat throttled in ~90% of periods for
        # over 90 minutes with the box 89% idle (2026-12-01).
        CPUWeight = 10;
      };
    };

    systemd.timers.auto-update = {
      enable = true;
      timerConfig = {
        # OnActiveSec, not OnBootSec: vor's boot can take 6+ minutes, so the
        # timer started after OnBootSec had already elapsed and never ran the
        # service. This counts from when the timer itself starts.
        OnActiveSec = "1min";
        OnUnitActiveSec = cfg.refreshInterval;
        # The triggers above are monotonic: if the first run is ever missed,
        # OnUnitActiveSec has nothing to count from and the host stays silent
        # for hours (vor, 2026-12-18 and 12-26: ~8h with no run). A wall-clock
        # trigger re-fires at the next hour regardless; Persistent only has an
        # effect on calendar timers. Running service is not restarted by extra
        # triggers, so this is harmless for hosts with a shorter
        # refreshInterval.
        OnCalendar = "hourly";
        Persistent = true;
      };
      wantedBy = [ "timers.target" ];
    };

    systemd.services.auto-update = {
      enable = true;
      # The timer fires a minute into boot, which used to beat DNS coming up: the
      # run failed with "Could not resolve host: github.com" on every boot.
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        NTFY_TOPIC_FILE = if cfg.ntfy.enable then cfg.ntfy.topicFile else "";
        HEALTHCHECK_UUID_FILE = if cfg.healthCheck.enable then cfg.healthCheck.uuidFile else "";
        HEALTHCHECK_URL = if cfg.healthCheck.enable then cfg.healthCheck.url else "";
        REBOOT = if cfg.reboot then "true" else "false";
        MAX_RETRIES = toString cfg.maxRetries;
        CONFIG_PATH = cfg.path;
        PRIMARY_REMOTE_URL = cfg.remotes.primary;
        FALLBACK_REMOTE_URL = cfg.remotes.fallback;
        GIT_COMMITTER_EMAIL = "admin@nel.family";
        GIT_COMMITTER_NAME = "Admin";
        USER = cfg.user;
      };
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = "${autoUpdateScript}/bin/auto-update";
        TimeoutStartSec = "6h";
        StateDirectory = "auto-update";
        Slice = "system-autoupdate.slice";
      };
      restartIfChanged = false;
    };

    # Wants= alone only pulls network-online.target in; without After= the
    # ping raced it and failed on every reboot with "Could not resolve host:
    # ntfy.sh" (whiskey, romeo), leaving the host "degraded". Even after
    # network-online, the resolver (tailscale/resolved) can lag a few seconds,
    # so curl also retries; --retry-all-errors is needed because curl does not
    # count a DNS failure as transient. Type=simple, so the retries never hold
    # up boot.
    systemd.services.startup-notify = lib.mkIf cfg.ntfy.enable {
      enable = true;
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" "nss-lookup.target" ];
      after = [ "network-online.target" "nss-lookup.target" ];
      serviceConfig = {
        Type = "simple";
        RemainAfterExit = true;
        Slice = "system-autoupdate.slice";
      };
      script = ''
        #!/usr/bin/env bash
        NTFY_TOPIC=$(cat ${cfg.ntfy.topicFile})
        ${pkgs.curl}/bin/curl --retry 12 --retry-delay 5 --retry-all-errors \
            -H "X-Title: $HOSTNAME has Started" \
            -H "X-Priority: 2" \
            -d "$HOSTNAME Has Booted!" \
            https://ntfy.sh/$NTFY_TOPIC
      '';
      restartIfChanged = false;
    };

    systemd.services.autoupdate-ntfy-client = lib.mkIf cfg.ntfy-refresh.enable {
      enable = true;
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      environment = {
        NTFY_REFRESH_TOPIC_FILE = cfg.ntfy-refresh.topicFile;
      };
      serviceConfig = {
        Type = "simple";
        User = "root";
        ExecStart = "${ntfy-refresh-client}/bin/ntfy-refresh-client";
        Slice = "system-autoupdate.slice";
      };
      restartIfChanged = true;
    };
  };
}
