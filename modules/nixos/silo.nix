# Silo media server (pkgs/silo), integrated mode: one process serving the web
# app, the API and the library scanner, with a local PostgreSQL database
# (peer auth over the socket) and its own Redis on a socket.
#
# Modelled on github:zekurio/silo-nix's module, trimmed to the one mode we
# run; that flake also covers split api/frontend/proxy/transcode-node
# deployments if we ever need them.
#
# What Nix controls vs the app:
# - `environment`: Silo saves the supported SILO_* settings on every start
#   and shows them read-only in the admin UI (list:
#   internal/config/env_settings.go upstream).
# - `settings`: the deployment document (SILO_CONFIG_FILE) declaring plugins
#   (e.g. OIDC sign-in) and AI providers, applied on every start.
# - `provision`: libraries and admin settings, which Silo takes only through
#   its admin API. silo-provision (./silo-provision.py) sets a fresh install
#   up itself with a local owner whose random password stays in
#   ${stateDir}/provision, then applies them after every start and switch.
#   It also sets access groups (from the sign-in provider's groups), holds
#   profiles to per-group limits (`tiers`, on a timer) and adds declared
#   profiles. It never edits item metadata.
# - Everything else -- accounts, most profiles -- lives in the database and
#   is set up in the app. Without `provision`, the first visitor of a fresh
#   install becomes the owner, so keep it unreachable until that is done.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.silo;
  json = pkgs.formats.json { };

  # Upstream defaults artwork, plugins and user databases under here, so it
  # is fixed rather than an option.
  stateDir = "/var/lib/silo";
  cacheDir = "/var/cache/silo";
  credsDir = "/run/credentials/silo.service";
  generatedKey = "${stateDir}/secret-key";
  redis = config.services.redis.servers.silo;

  provisionDir = "${stateDir}/provision";
  pcfg = cfg.provision;
  # Request integrations' key files, loaded by silo-provision alone: they
  # may belong to another service and only appear once it has run, which
  # must not keep Silo itself from starting.
  integrationKey = name: "request-integration-${name}";
  integrationKeys = lib.filterAttrs (_: i: i.apiKeyFile != null) pcfg.requestIntegrations;
  provisioning = lib.any (x: x != { }) [
    pcfg.libraries
    pcfg.settings
    pcfg.accessGroups
    pcfg.profiles
    pcfg.uploadedPlugins
    pcfg.requestIntegrations
  ] || pcfg.apiKeys != [ ] || pcfg.liveTV != null;
  tiered = pcfg.tiers != { };
  provisionFile = json.generate "silo-provision.json" {
    inherit (pcfg)
      username
      email
      libraries
      liveTV
      profiles
      tiers
      ;
    access_groups = pcfg.accessGroups;
    group_mapping = pcfg.groupMapping;
    uploaded_plugins = lib.mapAttrs (_: p: { inherit (p) file version config; }) pcfg.uploadedPlugins;
    request_integrations = lib.mapAttrs (name: i: {
      inherit (i) plugin capability config enabled;
      media_types = i.mediaTypes;
      base_url = i.baseUrl;
      api_key_file = if i.apiKeyFile == null then null else "${credsDir}/${integrationKey name}";
    }) pcfg.requestIntegrations;
    api_keys = pcfg.apiKeys;
    request_settings = pcfg.requestSettings;
    # The setup wizard is the provisioner's job now; marking it done keeps
    # the web app from offering it.
    settings = {
      "setup.completed" = "true";
    }
    // cfg.provision.settings;
  };
  provisioner = pkgs.writers.writePython3 "silo-provision" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./silo-provision.py);

  provisionUnit = {
    bindsTo = [ "silo.service" ];
    after = [ "silo.service" ];
    unitConfig.RequiresMountsFor = [ provisionDir ];
    environment = {
      SILO_URL = "http://127.0.0.1:${toString cfg.port}";
      SILO_PROVISION_PASSWORD_FILE = "${provisionDir}/owner-password";
      # fromFile paths name silo.service's credentials; this unit loads the
      # same files (and the request integrations' keys) under its own.
      SILO_CREDS_FROM = credsDir;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "silo";
      Group = "silo";
      ExecStart = "${provisioner} ${provisionFile}";
      UMask = "0077";
      LoadCredential =
        lib.mapAttrsToList (name: path: "${name}:${path}") cfg.credentials
        ++ lib.mapAttrsToList (name: i: "${integrationKey name}:${i.apiKeyFile}") integrationKeys;
      ReadWritePaths = [ provisionDir ];
      CapabilityBoundingSet = "";
      LockPersonality = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        # name resolution (nscd/resolved) for Audnexus
        "AF_UNIX"
      ];
    };
  };

  # libass needs real fonts to burn text subtitles into a transcode, and a
  # NixOS server has none unless asked.
  fontsConf = pkgs.makeFontsConf {
    fontDirectories = cfg.subtitleFonts;
    impureFontDirectories = [ ];
  };

  prepare = pkgs.writeShellScript "silo-prepare" ''
    set -eu
    umask 077
    # Whoever can write the plugin cache can swap a plugin binary and the
    # trust root its signature is checked against.
    install -d -m 0700 ${stateDir}/plugins
    ${lib.optionalString (cfg.secretKeyFile == null) ''
      if [ ! -s ${generatedKey} ]; then
        ${lib.getExe pkgs.openssl} rand -base64 48 > ${generatedKey}.tmp
        mv ${generatedKey}.tmp ${generatedKey}
      fi
    ''}
  '';

  # Silo's migrations want these. vector needs a superuser to create, so do
  # it as postgres and keep the silo role unprivileged.
  extensions = pkgs.writeShellApplication {
    name = "silo-postgresql-extensions";
    runtimeInputs = [ config.services.postgresql.package ];
    text = ''
      psql -d silo -v ON_ERROR_STOP=1 <<'SQL'
        CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public;
        CREATE EXTENSION IF NOT EXISTS pg_trgm;
        CREATE EXTENSION IF NOT EXISTS citext;
      SQL
    '';
  };
in
{
  options.services.silo = {
    enable = lib.mkEnableOption "the Silo media server";

    package = lib.mkPackageOption pkgs "silo-server" { };

    ffmpegPackage = lib.mkOption {
      type = lib.types.package;
      default = cfg.package.ffmpeg or pkgs.silo-ffmpeg;
      defaultText = lib.literalExpression "package.ffmpeg";
      description = "ffmpeg/ffprobe for Silo; the default carries Silo's filters.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Web app and API. Silo listens on every address.";
    };
    jellyfinPort = lib.mkOption {
      type = lib.types.port;
      default = 8096;
      description = "Jellyfin-compatible API, when enabled in Silo's settings.";
    };
    audiobookshelfPort = lib.mkOption {
      type = lib.types.port;
      default = 13378;
      description = "Audiobookshelf-compatible API, when enabled in Silo's settings.";
    };
    directUdpPort = lib.mkOption {
      type = lib.types.port;
      default = 8094;
      description = "UDP port for Silo's direct (NAT-traversing) connections.";
    };
    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open all four ports. Leave off behind a local reverse proxy.";
    };

    secretKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        File holding SECRET_KEY (at least 32 characters), which encrypts
        stored credentials and backups. Passed as a systemd credential, so
        only root has to read it. When null, a key is generated on first
        start at ${generatedKey}; back it up with the database.
      '';
    };

    settings = lib.mkOption {
      inherit (json) type;
      default = { };
      description = ''
        Silo's deployment document (SILO_CONFIG_FILE): plugins and AI
        providers, applied on every start. `apiVersion = 1` is added. It is
        in the Nix store: give secrets as `{ fromFile = "${credsDir}/<name>"; }`
        with the file in `credentials`. Schema:
        contracts/plugins/provisioning/v1/schema.json upstream.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        SILO_PUBLIC_URL = "https://media.example.com";
        SILO_HW_ACCEL = "auto";
      };
      description = "Extra environment (in the Nix store; no secrets).";
    };

    credentials = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = ''
        Secret files handed to the service as systemd credentials, readable
        by Silo at ${credsDir}/<name> whoever owns the original.
      '';
    };

    mediaDirs = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = ''
        Library roots. The service waits for their mounts (a scan of an
        unmounted library marks every file missing) and sees them read-only
        unless allowMediaWrites is set. The silo user needs read access.
      '';
    };
    allowMediaWrites = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Let Silo write mediaDirs (deleting media, saving sidecar metadata).";
    };

    subtitleFonts = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [
        pkgs.noto-fonts
        pkgs.noto-fonts-cjk-sans
      ];
      defaultText = lib.literalExpression "[ pkgs.noto-fonts pkgs.noto-fonts-cjk-sans ]";
      description = "Fonts FFmpeg uses to burn text subtitles into transcodes.";
    };

    provision = {
      liveTV = lib.mkOption {
        default = null;
        description = "Private Live TV playlist and XMLTV guide. Non-admins need an explicit grant.";
        type = lib.types.nullOr (lib.types.submodule {
          options = {
            playlist = lib.mkOption { type = lib.types.str; };
            guide = lib.mkOption { type = lib.types.str; };
            streamLimit = lib.mkOption { type = lib.types.ints.between 1 16; };
            sportsGroups = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Access groups whose non-child profiles receive FastChannels Sports.";
            };
            sportsProfiles = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf lib.types.str);
              default = { };
              description = "Additional non-child profiles by username for FastChannels Sports.";
            };
          };
        });
      };
      username = lib.mkOption {
        type = lib.types.str;
        default = "nixos-provision";
        description = "The local owner silo-provision creates and signs in as.";
      };
      email = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "That owner's address (Silo requires one).";
      };
      libraries = lib.mkOption {
        type = lib.types.attrsOf json.type;
        default = { };
        example = {
          Movies = {
            type = "movies";
            paths = [ "/srv/media/movies" ];
          };
        };
        description = ''
          Libraries by name: the LibraryCreate fields (`type`, `paths`, and
          optional ones such as `metadata_language`). Missing ones are added
          and declared fields kept as given; undeclared libraries are left
          alone. `providers` sets metadata provider chains by content level,
          as capability ids in order, e.g.
          `{ audiobook = [ "audiobook-metadata" ]; }`; undeclared levels
          keep theirs. A plugin's capability needs the plugin installed
          (`settings.plugins`).
        '';
      };
      settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "recommendations.enabled" = "true";
        };
        description = ''
          Admin settings (string values, as PUT /api/v2/admin/settings takes
          them) written whenever they differ. Prefer `environment` for the
          SILO_* settings, which the admin UI then shows read-only.
        '';
      };
      accessGroups = lib.mkOption {
        type = lib.types.attrsOf json.type;
        default = { };
        example = {
          Kids.requests_allowed = false;
        };
        description = ''
          Access groups by name: the AdminAccessGroupBody fields (libraries,
          streams, requests, ...). Missing ones are added and declared fields
          kept as given; undeclared groups are left alone. Groups hold no
          rating limits; see `tiers`.
        '';
      };
      groupMapping = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              plugin = lib.mkOption {
                type = lib.types.str;
                default = "silo.auth.oidc";
                description = "The sign-in plugin whose groups are mapped.";
              };
              rules = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      group = lib.mkOption {
                        type = lib.types.str;
                        description = "The provider's group, as its groups claim names it.";
                      };
                      accessGroup = lib.mkOption {
                        type = lib.types.str;
                        description = "The access group its members get.";
                      };
                    };
                  }
                );
                description = "In order: the first group a person is in decides.";
              };
              fallback = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The access group of someone in none of the groups, or whose
                  groups are unknown. Make it the most restricted one.
                '';
              };
            };
          }
        );
        default = null;
        description = ''
          Access groups from the sign-in provider's groups, applied by Silo
          at every sign-in. Admins are never placed, and an account an
          administrator moved by hand stays where it was put.
        '';
      };
      tiers = lib.mkOption {
        type = lib.types.attrsOf json.type;
        default = { };
        example = {
          Kids = {
            max_content_rating = "PG";
            max_advisory_age = 8;
            is_child = true;
          };
        };
        description = ''
          Profile limits by access group name (`max_content_rating`,
          `max_advisory_age`, `require_advisory_age`, `is_child`). Every
          profile of a non-admin account in the group is held to them, every
          `tierInterval`: looser or missing limits are tightened, stricter
          ones stay. The account holder manages their own main profile, so
          this is what keeps it within the tier.
        '';
      };
      tierInterval = lib.mkOption {
        type = lib.types.str;
        default = "5min";
        description = "How often `tiers` (and the rest of `provision`) are re-applied.";
      };
      profiles = lib.mkOption {
        type = lib.types.attrsOf (lib.types.attrsOf json.type);
        default = { };
        example = {
          alice.Kids = {
            is_child = true;
            max_content_rating = "PG";
          };
        };
        description = ''
          Household profiles by account username, then profile name: the
          ProfileCreate fields. Added once the account exists (an authentik
          account appears at its first sign-in), and declared fields kept as
          given.
        '';
      };
      uploadedPlugins = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              file = lib.mkOption {
                type = lib.types.path;
                description = "The plugin binary, uploaded as is (Silo reads its manifest by running it).";
              };
              version = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The version the binary reports. Uploaded again whenever the
                  installed one differs, so give each build its own.
                '';
              };
              config = lib.mkOption {
                type = lib.types.attrsOf json.type;
                default = { };
                description = ''
                  Global config by schema key: the entry's fields. Secrets as
                  `{ fromFile = "${credsDir}/<name>"; }` with the file in
                  `credentials`, or `{ siloApiKey = "<name>"; }` for a key
                  from `apiKeys`. Written only when it changes, because Silo
                  restarts a plugin on every config save.
                '';
              };
            };
          }
        );
        default = { };
        description = ''
          Plugins not in Silo's catalogs (the deployment document only
          installs catalog ones), by plugin id. Installed unsigned, like an
          admin upload.
        '';
      };
      requestSettings = lib.mkOption {
        inherit (json) type;
        default = { };
        example = {
          requests_enabled = true;
          global_auto_approval_enabled = false;
        };
        description = ''
          Server-wide request settings, as PUT /api/v2/admin/request-settings
          takes them (requests_enabled, global_max_requests,
          global_window_days, global_auto_approval_enabled,
          force_dual_quality, watchlist_requests). Only the keys given are
          managed; the rest keep their stored values.
        '';
      };
      requestIntegrations = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              plugin = lib.mkOption {
                type = lib.types.str;
                description = "The plugin id providing the request router.";
              };
              capability = lib.mkOption {
                type = lib.types.str;
                description = "Its request_router.v1 capability id.";
              };
              mediaTypes = lib.mkOption {
                type = lib.types.listOf (lib.types.enum [ "movie" "series" ]);
                default = [ "movie" "series" ];
                description = "What it takes.";
              };
              baseUrl = lib.mkOption {
                type = lib.types.str;
                default = "";
                description = "The service address, for routers that call one.";
              };
              apiKeyFile = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = ''
                  A file holding the service's API key. Only silo-provision
                  loads it (as root, through LoadCredential), so it may
                  belong to another service; order that service's key
                  making before silo-provision.
                '';
              };
              config = lib.mkOption {
                inherit (json) type;
                default = { };
                description = "The connection's plugin_config.";
              };
              enabled = lib.mkOption {
                type = lib.types.bool;
                default = true;
              };
            };
          }
        );
        default = { };
        description = ''
          Request integrations (Settings > Requests connections) by name,
          added when missing and kept as declared. Undeclared ones are left
          alone.
        '';
      };
      apiKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "requests-holyarrs" ];
        description = ''
          Owner API keys (full admin), labelled "nixos: <name>" in Silo, for
          plugins that call Silo's own API: give one to a plugin as
          `{ siloApiKey = "<name>"; }` in its config. A key is made again if
          Silo loses it, and removed once no longer listed. Keys made in the
          app are left alone.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.environment ? SECRET_KEY);
        message = "services.silo: use secretKeyFile, not environment.SECRET_KEY (that lands in the Nix store).";
      }
      {
        assertion = cfg.allowMediaWrites -> cfg.mediaDirs != [ ];
        message = "services.silo.allowMediaWrites needs mediaDirs.";
      }
      {
        assertion = provisioning -> cfg.provision.email != "";
        message = "services.silo.provision needs provision.email for the owner it creates.";
      }
    ];

    systemd.tmpfiles.rules = lib.optional provisioning "d ${provisionDir} 0700 silo silo -";

    systemd.services.silo-provision = lib.mkIf provisioning (
      provisionUnit
      // {
        description = "Apply Silo's declared libraries, settings, groups and profiles";
        # multi-user.target too, so a switch that changes only the
        # declaration (not silo itself) still runs it.
        wantedBy = [
          "silo.service"
          "multi-user.target"
        ];
      }
    );

    # A new account (a first sign-in) gets its tier's limits within this.
    systemd.timers.silo-provision = lib.mkIf (provisioning && tiered) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = pcfg.tierInterval;
        OnUnitInactiveSec = pcfg.tierInterval;
      };
    };

    users.groups.silo = { };
    users.users.silo = {
      isSystemUser = true;
      group = "silo";
      home = stateDir;
      description = "Silo media server";
    };

    services.postgresql = {
      enable = true;
      extensions = ps: [ ps.pgvector ];
      ensureDatabases = [ "silo" ];
      ensureUsers = [
        {
          name = "silo";
          ensureDBOwnership = true;
        }
      ];
    };

    systemd.services.silo-postgresql-extensions = {
      description = "PostgreSQL extensions for Silo";
      partOf = [ "postgresql.service" ];
      requires = [ "postgresql-setup.service" ];
      after = [ "postgresql-setup.service" ];
      before = [ "silo.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "postgres";
        ExecStart = lib.getExe extensions;
      };
    };

    services.redis.servers.silo = {
      enable = true;
      port = 0; # socket only
      # Playback sessions revoked before a crash must stay revoked after it.
      appendOnly = lib.mkDefault true;
    };

    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPorts = [
        cfg.port
        cfg.jellyfinPort
        cfg.audiobookshelfPort
      ];
      allowedUDPPorts = [ cfg.directUdpPort ];
    };

    systemd.services.silo =
      let
        backing = [
          "postgresql.service"
          "silo-postgresql-extensions.service"
          "redis-silo.service"
        ];
      in
      {
        description = "Silo media server";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        requires = backing;
        after = [ "network-online.target" ] ++ backing;
        unitConfig.RequiresMountsFor = cfg.mediaDirs;

        # Backups shell out to pg_dump/pg_restore, which must be at least the
        # server's major version.
        path = [
          cfg.ffmpegPackage
          config.services.postgresql.package
        ];

        environment = {
          PORT = toString cfg.port;
          JF_PORT = toString cfg.jellyfinPort;
          ABS_PORT = toString cfg.audiobookshelfPort;
          SILO_NET_DIRECT_UDP_PORT = toString cfg.directUdpPort;
          HOME = stateDir;
          FONTCONFIG_FILE = fontsConf;
          SILO_TRANSCODE_DIR = "${cacheDir}/transcode";
          SILO_DOWNLOAD_ARTIFACT_DIR = "${cacheDir}/download-artifacts";
          SILO_PLUGIN_CACHE_DIR = "${stateDir}/plugins";
          SECRET_KEY_FILE = if cfg.secretKeyFile == null then generatedKey else "${credsDir}/secret-key";
          DATABASE_URL = "postgres://silo@/silo?host=/run/postgresql&sslmode=disable";
          REDIS_URL = "unix://${redis.unixSocket}";
          # Without CAP_NET_ADMIN Silo can't raise socket buffers and warns
          # about it on every start.
          SILO_NET_TCP_SEND_BUFFER = "off";
        }
        // lib.optionalAttrs (cfg.settings != { }) {
          SILO_CONFIG_FILE = json.generate "silo-deployment.json" ({ apiVersion = 1; } // cfg.settings);
        }
        // cfg.environment;

        serviceConfig = {
          User = "silo";
          Group = "silo";
          # GPU render nodes, and the Redis socket.
          SupplementaryGroups = [
            "render"
            "video"
            redis.group
          ];
          StateDirectory = "silo";
          StateDirectoryMode = "0750";
          CacheDirectory = "silo";
          CacheDirectoryMode = "0750";
          # Silo reads a .env from its working directory.
          WorkingDirectory = stateDir;
          UMask = "0027";

          LoadCredential =
            lib.optional (cfg.secretKeyFile != null) "secret-key:${cfg.secretKeyFile}"
            ++ lib.mapAttrsToList (name: path: "${name}:${path}") cfg.credentials;

          ExecStartPre = [ prepare ];
          ExecStart = lib.getExe cfg.package;
          # The admin UI's restart button exits cleanly.
          Restart = "always";
          RestartSec = 5;
          # Drains requests and playback for up to ~110s after its delay.
          TimeoutStopSec = 120;

          # No DeviceAllow: hardware transcoding opens the GPU.
          CapabilityBoundingSet = "";
          LockPersonality = true;
          NoNewPrivileges = true;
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
          ReadWritePaths = lib.optionals cfg.allowMediaWrites cfg.mediaDirs;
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
}
