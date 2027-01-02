{
  config,
  lib,
  pkgs,
  ...
}:
# recast: encodes what HolyArrs imports to AV1, and deletes torrents once
# their seed policy is met (pkgs/recast/README.md). It changes names in the
# media library and deletes torrents, so it starts out as a dry run.
#
# Exercised against a real qBittorrent by pkgs/recast/nixos-test.nix.
let
  cfg = config.services.recast;
  inherit (lib) mkOption types;
  json = pkgs.formats.json { };
  num = types.either types.int types.float;

  # In the store, so it can be read by `recast status`: no secrets in it.
  configFile = json.generate "recast.json" {
    inherit (cfg)
      dryRun
      listen
      mediaDir
      libraries
      originalsDir
      workDir
      staleDirs
      pollSeconds
      settleMinutes
      profiles
      skip
      seeding
      backfill
      minSavingPercent
      minFreeBytes
      ;
    inherit (cfg) stateDir;
    qbittorrent = { inherit (cfg.qbittorrent) url category keepTag; };
    holyarrs = {
      inherit (cfg.holyarrs) url;
      keyFile = "/run/credentials/recast.service/holyarrs-key";
    };
    silo = {
      inherit (cfg.silo) url;
      keyFile = "/run/credentials/recast.service/silo-key";
    };
  };
  checkedConfig = pkgs.runCommand "recast-checked.json" { } ''
    ${lib.getExe cfg.package} check-config ${configFile}
    cp ${configFile} $out
  '';

  cli = pkgs.writeShellScriptBin "recast" ''
    exec ${lib.getExe cfg.package} "''${1:-status}" ${checkedConfig}
  '';

  seedRule = types.submodule {
    options = {
      requiredRatio = mkOption {
        type = num;
        description = "Nothing is deleted below this ratio.";
      };
      requiredDays = mkOption {
        type = num;
        default = 0;
        description = "Days of seeding that meet the required level in place of the ratio; 0: only the ratio does.";
      };
      goalRatio = mkOption {
        type = num;
        description = "At this ratio the torrent is deleted at once.";
      };
      timeoutDays = mkOption {
        type = num;
        description = "Days of seeding after which the required level is enough.";
      };
    };
  };

  profile = types.submodule {
    options = {
      preset = mkOption {
        type = types.int;
        default = 5;
        description = "SVT-AV1 preset.";
      };
      crf = mkOption {
        type = types.int;
        description = "SVT-AV1 CRF; higher is smaller.";
      };
      retryCrf = mkOption {
        type = types.int;
        default = 0;
        description = "CRF of a second try when minVmaf is missed; 0: none.";
      };
      maxHeight = mkOption {
        type = types.int;
        default = 0;
        description = "Scale down to this class (720); 0: never.";
      };
      minVmaf = mkOption {
        type = num;
        description = "The worst of three sampled pieces must score this, or the original stays.";
      };
    };
  };
in
{
  options.services.recast = {
    enable = lib.mkEnableOption "recast, the media library encoder";
    package = mkOption {
      type = types.package;
      default = pkgs.recast;
      defaultText = lib.literalExpression "pkgs.recast";
      description = "recast.";
    };
    dryRun = mkOption {
      type = types.bool;
      default = true;
      description = "Only look and report (`recast status`): no encode, swap or delete.";
    };
    group = mkOption {
      type = types.str;
      default = "media";
      description = "Group that can write the library and the downloads.";
    };
    stateDir = mkOption {
      type = types.path;
      default = "/var/lib/recast";
      description = "Where its database lives.";
    };
    listen = mkOption {
      type = types.str;
      default = "127.0.0.1:8127";
      description = "Status API, unauthenticated: keep it on loopback.";
    };

    mediaDir = mkOption {
      type = types.path;
      description = "Holds the libraries and the downloads, on one filesystem.";
    };
    libraries = mkOption {
      type = types.listOf types.str;
      default = [ "movies" "tv" ];
      description = "Library folders in mediaDir.";
    };
    originalsDir = mkOption {
      type = types.str;
      default = "originals";
      description = "Folder in mediaDir for the originals still being seeded, laid out like the libraries.";
    };
    workDir = mkOption {
      type = types.str;
      default = ".recast";
      description = "Folder in mediaDir for encodes in progress; emptied at every start.";
    };
    staleDirs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Folders in mediaDir that hardlink library files but seed nothing. Never touched; files linked there are encoded last.";
    };

    pollSeconds = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Time between rounds.";
    };
    settleMinutes = mkOption {
      type = types.ints.unsigned;
      default = 10;
      description = "A file must have been left alone this long before it is looked at.";
    };

    # One option per level, so setting one of them keeps the others.
    profiles = lib.genAttrs [ "normal" "small" "small-720p" ] (
      level:
      mkOption {
        type = profile;
        description = "How level ${level} encodes.";
        default = {
          normal = {
            crf = 28;
            retryCrf = 22;
            minVmaf = 92;
          };
          small = {
            crf = 40;
            retryCrf = 34;
            minVmaf = 86;
          };
          small-720p = {
            crf = 38;
            maxHeight = 720;
            minVmaf = 80;
          };
        }
        .${level};
      }
    );

    skip = {
      hdr = mkOption {
        type = types.bool;
        default = false;
        description = "Leave HDR alone. Dolby Vision always is.";
      };
      maxHeight = mkOption {
        type = types.int;
        default = 0;
        description = "Below 2160: leave 4K alone; 0: don't.";
      };
      efficientKbps = mkOption {
        type = types.attrsOf types.int;
        default = {
          "2160" = 12000;
          "1080" = 3500;
          "720" = 1800;
          "480" = 1000;
        };
        description = "HEVC at or under this bitrate isn't worth encoding again.";
      };
    };

    seeding = {
      public = mkOption {
        type = seedRule;
        default = {
          requiredRatio = 1.0;
          goalRatio = 2.0;
          timeoutDays = 30;
        };
        description = "For torrents not marked private.";
      };
      private = mkOption {
        type = seedRule;
        default = {
          requiredRatio = 1.0;
          requiredDays = 30;
          goalRatio = 2.0;
          timeoutDays = 90;
        };
        description = "For private torrents.";
      };
      trackers = mkOption {
        type = types.attrsOf seedRule;
        default = { };
        description = "Tracker host name -> its own rule.";
      };
    };

    backfill = {
      enable = lib.mkEnableOption "encoding what nothing seeds any more";
      minFreeBytes = mkOption {
        type = types.int;
        default = 1500 * 1000 * 1000 * 1000;
        description = "Backfill pauses below this much free space.";
      };
    };
    minSavingPercent = mkOption {
      type = num;
      default = 15;
      description = "An encode that saves less is thrown away.";
    };
    minFreeBytes = mkOption {
      type = types.int;
      default = 200 * 1000 * 1000 * 1000;
      description = "No encode starts that could leave less free than this.";
    };

    qbittorrent = {
      url = mkOption {
        type = types.str;
        description = "qBittorrent's web API, without sign-in.";
      };
      category = mkOption {
        type = types.str;
        default = "holyarrs";
        description = "Only torrents in this category are ever deleted.";
      };
      keepTag = mkOption {
        type = types.str;
        default = "holyarrs-keep";
        description = "A torrent with this tag is never deleted.";
      };
    };
    holyarrs = {
      url = mkOption {
        type = types.str;
        description = "HolyArrs.";
      };
      keyFile = mkOption {
        type = types.path;
        description = "HolyArrs API key with the scope all.";
      };
    };
    silo = {
      url = mkOption {
        type = types.str;
        description = "Silo.";
      };
      keyFile = mkOption {
        type = types.path;
        description = "Silo admin API key.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.recast = {
      isSystemUser = true;
      group = "recast";
      extraGroups = [ cfg.group ];
      description = "recast";
    };
    users.groups.recast = { };

    environment.systemPackages = [ cli ];

    systemd.tmpfiles.rules = lib.optional (cfg.stateDir != "/var/lib/recast") "d '${cfg.stateDir}' 0750 recast recast - -";

    systemd.services.recast = {
      description = "Media library encoder";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      unitConfig = {
        RequiresMountsFor = [ cfg.stateDir cfg.mediaDir ];
        # Its keys may take a while to be made on a first start.
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        User = "recast";
        # The group new files and folders get, so HolyArrs can manage them.
        Group = cfg.group;
        UMask = "0002";
        ExecStart = "${lib.getExe cfg.package} serve ${checkedConfig}";
        StateDirectory = lib.mkIf (cfg.stateDir == "/var/lib/recast") "recast";
        StateDirectoryMode = "0750";
        LoadCredential = [
          "holyarrs-key:${cfg.holyarrs.keyFile}"
          "silo-key:${cfg.silo.keyFile}"
        ];
        Restart = "always";
        RestartSec = 30;

        # An encode takes hours and nobody waits for it.
        Nice = 19;
        CPUWeight = lib.mkDefault 10;
        IOWeight = lib.mkDefault 10;
        IOSchedulingClass = "idle";
        MemoryHigh = lib.mkDefault "8G";
        MemoryMax = lib.mkDefault "12G";

        CapabilityBoundingSet = "";
        LockPersonality = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.stateDir ] ++ lib.optional (!cfg.dryRun) cfg.mediaDir;
        RemoveIPC = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        # SVT-AV1 pins and renices its threads, which @system-service allows.
        SystemCallFilter = [ "@system-service" ];
      };
    };
  };
}
