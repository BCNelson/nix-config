# HolyArrs (pkgs/holyarrs): one app in place of Sonarr, Radarr, Lidarr,
# Prowlarr, Bazarr and Seerr.
#
# It is unusually declarable. `settings` becomes HOLYARRS_CONFIG_FILE, a YAML
# document HolyArrs applies at every start before serving (upstream
# docs/run/config-file.md): Library folders, Downloaders, Sources, media
# servers, alerts, Pick rules and every settings/<name> block. Entries are
# matched by path or name; what the file lacks is added, what differs is set
# back to the file, and nothing is ever removed. Secrets go in as
# `{ from_file = "/run/credentials/holyarrs.service/<name>"; }` with the
# file in `credentials`. The titles themselves are not in the file (use the
# importer or a backup for those).
#
# What the file cannot hold goes through the API instead: `provision`
# (people's permissions and ask limits, and settings with no config-file
# block, PUT as given) and `apiKeys`. A random owner API key is written to
# /run/holyarrs before every start (HOLYARRS_API_KEY_FILE, which replaces
# the previous start's), and holyarrs-provision.service
# (./holyarrs-provision.py) uses it and then deletes it, so it lasts only as
# long as one run. Declared API keys are made by that run; HolyArrs picks
# their values and shows them once, so they are kept in
# <dataDir>/api-keys/<name> for other services to LoadCredential.
#
# The owner is made at first start from `owner` (no wizard, so nobody can
# claim a fresh install first); the config file needs an owner to apply.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.holyarrs;
  yaml = pkgs.formats.yaml { };
  json = pkgs.formats.json { };
  credsDir = "/run/credentials/holyarrs.service";
  inStateDirectory = lib.hasPrefix "/var/lib/" cfg.dataDir;

  keysDir = "${cfg.dataDir}/api-keys";
  provisionKey = "/run/holyarrs/provision.key";
  provisionFile = json.generate "holyarrs-provision.json" {
    inherit (cfg.provision) put people askLimits;
    inherit (cfg) apiKeys;
  };
  provisioning =
    cfg.apiKeys != { }
    || cfg.provision.put != { }
    || cfg.provision.people != { }
    || cfg.provision.askLimits != { };
  provisioner = pkgs.writers.writePython3 "holyarrs-provision" {
    # Black's line lengths, and its slice spacing.
    flakeIgnore = [ "E501" "E203" "W503" ];
  } (builtins.readFile ./holyarrs-provision.py);
  # 32 random bytes, URL-safe base64 without padding: the form HolyArrs
  # requires (it refuses to start on anything else).
  makeProvisionKey = pkgs.writeShellScript "holyarrs-provision-key" ''
    umask 077
    key=$(${pkgs.coreutils}/bin/head -c 32 /dev/urandom | ${pkgs.coreutils}/bin/base64 -w0 | ${pkgs.coreutils}/bin/tr '+/' '-_' | ${pkgs.coreutils}/bin/tr -d '=')
    printf 'hak_%s' "$key" > ${provisionKey}
  '';
in
{
  options.services.holyarrs = {
    enable = lib.mkEnableOption "HolyArrs";

    package = lib.mkPackageOption pkgs "holyarrs" { };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/holyarrs";
      description = ''
        Config folder: SQLite databases, the vault's master key
        (holyarrs.key) and backups. Must be a local filesystem; HolyArrs
        refuses NFS/SMB and most FUSE mounts.
      '';
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address to listen on. Keep it local behind a reverse proxy.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 6262;
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "holyarrs";
    };
    group = lib.mkOption {
      type = lib.types.str;
      default = "holyarrs";
    };
    extraGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Groups that give access to the media and download folders.";
    };

    mediaDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Library and download folders HolyArrs moves, links and deletes files
        in. The service waits for their mounts and may write only there
        (and in dataDir).
      '';
    };

    owner = {
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Owner made at first start if there is none yet.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "That owner's password; read only while no owner exists.";
      };
    };

    settings = lib.mkOption {
      inherit (yaml) type;
      default = { };
      description = "The config file (HOLYARRS_CONFIG_FILE); `version = 1` is added.";
    };

    credentials = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = "Secret files passed as systemd credentials, at ${credsDir}/<name>.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra HOLYARRS_* environment (upstream docs/reference/env-vars.md).";
    };

    apiKeys = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.scopes = lib.mkOption {
            type = lib.types.listOf (
              lib.types.enum [
                "all"
                "control"
              ]
            );
            default = [ "all" ];
            description = "all: every route but the controls; control: the controls.";
          };
        }
      );
      default = { };
      example = {
        homepage.scopes = [ "all" ];
      };
      description = ''
        Owner API keys, labelled "nixos: <name>" in HolyArrs. The value is
        HolyArrs' to pick, so it lands in ${"<dataDir>"}/api-keys/<name>
        (0400, the HolyArrs user) once made; read it with LoadCredential.
        A key is made again if that file goes missing or its scopes change,
        and removed when no longer listed. Keys made in the app are left
        alone.
      '';
    };

    provision = {
      put = lib.mkOption {
        inherit (json) type;
        default = { };
        example = {
          "/api/v1/users/new-people".perms = [ "ask" ];
          "/api/v1/backups/settings".preset = "balanced";
        };
        description = ''
          API path -> body, sent as PUT after every start. For settings the
          config file has no block for (the API reference is at
          /api/v1/openapi.json). `{ from_file = "${credsDir}/<name>"; }`
          anywhere in a body is replaced by that credential.
        '';
      };
      people = lib.mkOption {
        inherit (json) type;
        default = { };
        example = {
          alice.perms = [ "ask" "auto_approve" ];
        };
        description = ''
          Person name -> body for PUT /api/v1/users/{id} (role, perms, state,
          max_rating). People who have not joined yet are skipped until a
          later start. Not the owner.
        '';
      };
      askLimits = lib.mkOption {
        inherit (json) type;
        default = { };
        example = {
          alice.movies_per_week = 5;
        };
        description = "Person name -> body for PUT /api/v1/ask-limits/{id}.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.owner.name == null) == (cfg.owner.passwordFile == null);
        message = "services.holyarrs.owner: set both name and passwordFile, or neither.";
      }
      {
        assertion = cfg.settings != { } -> cfg.owner.name != null;
        message = "services.holyarrs.settings needs an owner (services.holyarrs.owner) to apply.";
      }
      {
        assertion = provisioning -> cfg.owner.name != null;
        message = "services.holyarrs.provision and apiKeys use an owner API key, so they need services.holyarrs.owner.";
      }
    ];

    users.groups = lib.mkIf (cfg.group == "holyarrs") { holyarrs = { }; };
    users.users = lib.mkIf (cfg.user == "holyarrs") {
      holyarrs = {
        isSystemUser = true;
        inherit (cfg) group extraGroups;
        home = cfg.dataDir;
        description = "HolyArrs";
      };
    };

    services.holyarrs.credentials = lib.mkIf (cfg.owner.passwordFile != null) {
      owner-password = cfg.owner.passwordFile;
    };

    systemd = {
      tmpfiles.rules =
        lib.optional (!inStateDirectory) "d '${cfg.dataDir}' 0750 ${cfg.user} ${cfg.group} - -"
        ++ lib.optional provisioning "d '${keysDir}' 0700 ${cfg.user} ${cfg.group} - -";

      services.holyarrs-provision = lib.mkIf provisioning {
        description = "Apply services.holyarrs.provision and apiKeys";
        # Every start of HolyArrs (an app restart included) makes a new key and
        # runs this again; it goes down with HolyArrs.
        wantedBy = [ "holyarrs.service" ];
        bindsTo = [ "holyarrs.service" ];
        after = [ "holyarrs.service" ];
        unitConfig.RequiresMountsFor = [ keysDir ];
        environment = {
          HOLYARRS_URL = "http://${
            if cfg.listenAddress == "0.0.0.0" then "127.0.0.1" else cfg.listenAddress
          }:${toString cfg.port}";
          HOLYARRS_KEY_FILE = provisionKey;
          HOLYARRS_KEYS_DIR = keysDir;
          HOLYARRS_CREDS_FROM = credsDir;
        };
        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          Group = cfg.group;
          ExecStart = "${provisioner} ${provisionFile}";
          LoadCredential = lib.mapAttrsToList (name: path: "${name}:${path}") cfg.credentials;
          UMask = "0077";

          CapabilityBoundingSet = "";
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
          # "-": a run without the directory fails with its own message
          # rather than in namespace setup.
          ReadWritePaths = [
            keysDir
            "-/run/holyarrs"
          ];
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          SystemCallArchitectures = "native";
        };
      };

      services.holyarrs = {
        description = "HolyArrs";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        unitConfig.RequiresMountsFor = [ cfg.dataDir ] ++ cfg.mediaDirs;

        environment = {
          HOLYARRS_ADDR = "${cfg.listenAddress}:${toString cfg.port}";
          # NixOS moves the version; don't nag about new releases.
          HOLYARRS_UPDATE_CHECK = "off";
          TZ = if config.time.timeZone != null then config.time.timeZone else "UTC";
        }
        // lib.optionalAttrs (cfg.owner.name != null) {
          HOLYARRS_OWNER_NAME = cfg.owner.name;
          HOLYARRS_OWNER_PASSWORD_FILE = "${credsDir}/owner-password";
        }
        // lib.optionalAttrs (cfg.settings != { }) {
          HOLYARRS_CONFIG_FILE = yaml.generate "holyarrs.yaml" ({ version = 1; } // cfg.settings);
        }
        // lib.optionalAttrs provisioning {
          HOLYARRS_API_KEY_FILE = provisionKey;
          # control too, so it can make declared keys that need it.
          HOLYARRS_API_KEY_SCOPES = "all,control";
        }
        // cfg.environment;

        # The provisioning key is only good for one run, so a change to what is
        # provisioned restarts HolyArrs (and with it the run) for a new key.
        restartTriggers = lib.optionals provisioning [
          provisionFile
          provisioner
        ];

        serviceConfig = {
          # The provisioning key, new for every start; gone when HolyArrs stops.
          RuntimeDirectory = lib.mkIf provisioning "holyarrs";
          RuntimeDirectoryMode = "0700";
          ExecStartPre = lib.mkIf provisioning [ "${makeProvisionKey}" ];
          User = cfg.user;
          Group = cfg.group;
          ExecStart = "${lib.getExe cfg.package} -config ${cfg.dataDir}";
          StateDirectory = lib.mkIf inStateDirectory (lib.removePrefix "/var/lib/" cfg.dataDir);
          StateDirectoryMode = "0750";
          WorkingDirectory = cfg.dataDir;
          # Group-writable, so the downloader and the media server (same group)
          # can work on what HolyArrs files.
          UMask = "0002";
          LoadCredential = lib.mapAttrsToList (name: path: "${name}:${path}") cfg.credentials;

          # A restart from the app, and applying a restored backup (exit 75),
          # both expect to be started again.
          Restart = "always";
          RestartSec = 5;
          # Its own target is 384 MiB; this only stops a runaway.
          MemoryMax = "2G";

          CapabilityBoundingSet = "";
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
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
          ReadWritePaths = [ cfg.dataDir ] ++ cfg.mediaDirs;
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
        };
      };
    };
  };
}
