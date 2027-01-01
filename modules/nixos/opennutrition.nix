{
  config,
  lib,
  pkgs,
  ...
}:
# openNutrition: self-hosted food diary, run natively instead of from upstream's
# compose stack. One Next.js server on loopback behind an nginx vhost, its data
# in the host's PostgreSQL (peer auth, so no password), and a one-off that loads
# the food databases.
#
# Sign-in is single sign-on only: the OIDC support is ours
# (pkgs/opennutrition/oidc.patch), and every local way to *create* an account is
# closed. That matters more here than usual, because upstream makes the first
# account on an empty server its admin, whoever it belongs to.
#
# Exercised end-to-end by pkgs/opennutrition/nixos-test.nix.
let
  cfg = config.services.bcnelson.opennutrition;
  inherit (lib) mkIf mkOption mkEnableOption types;

  user = "opennutrition"; # also the database and its role: peer auth needs them equal

  environment =
    {
      # postgres.js takes a socket directory only from PGHOST, not from the URL.
      DATABASE_URL = "postgres:///${user}";
      PGHOST = "/run/postgresql";
      PGUSER = user;
    };

  hardening = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    CapabilityBoundingSet = [""];
    RestrictSUIDSGID = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectControlGroups = true;
    ProtectProc = "invisible";
    RestrictNamespaces = true;
    LockPersonality = true;
    RestrictRealtime = true;
    RemoveIPC = true;
    # AF_UNIX: PostgreSQL's socket, and nscd for DNS.
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
    SystemCallArchitectures = "native";
    SystemCallFilter = ["@system-service" "~@privileged"];
    SystemCallErrorNumber = "EPERM";
    # No MemoryDenyWriteExecute: V8 JITs. No PrivateUsers: peer auth needs the
    # real uid on the PostgreSQL side of the socket.
    UMask = "0077";
  };
in {
  options.services.bcnelson.opennutrition = {
    enable = mkEnableOption "openNutrition food diary";

    package = mkOption {
      type = types.package;
      default = pkgs.opennutrition;
      defaultText = lib.literalExpression "pkgs.opennutrition";
      description = "The openNutrition package.";
    };

    foods = mkOption {
      type = types.listOf types.path;
      default = [
        "${pkgs.opennutrition-foods}/sr_legacy_2018-04.json.gz"
        "${pkgs.opennutrition-foods}/survey_2024-10-31.json.gz"
      ];
      defaultText = lib.literalMD "USDA SR Legacy and FNDDS";
      description = ''
        USDA FoodData Central JSON files loaded on top of the small set upstream
        bundles. Loaded once, and again whenever this list or the package changes.
      '';
    };

    host = mkOption {
      type = types.str;
      example = "nutrition.example.com";
      description = ''
        Public hostname. Passkeys people add to their account are bound to it, so
        changing it later invalidates them.
      '';
    };

    useACME = mkOption {
      type = types.bool;
      default = true;
      description = "Terminate TLS with an ACME certificate. Off is for tests.";
    };

    port = mkOption {
      type = types.port;
      default = 3112;
      description = "Loopback port the server listens on.";
    };

    uploadDir = mkOption {
      type = types.path;
      example = "/var/lib/opennutrition";
      description = ''
        Meal photos people chose to keep. Everything else is in PostgreSQL.
      '';
    };

    environmentFile = mkOption {
      type = types.path;
      description = "Environment file with OIDC_CLIENT_SECRET, read by systemd as root.";
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = {};
      description = "Further settings (upstream's .env.example). World-readable: no secrets.";
    };

    oidc = {
      issuer = mkOption {
        type = types.str;
        example = "https://auth.example.com/application/o/opennutrition/";
        description = "Issuer URL; discovery is read from below it.";
      };
      clientId = mkOption {
        type = types.str;
        default = "opennutrition";
        description = "OAuth2 client id registered with the provider.";
      };
      name = mkOption {
        type = types.str;
        default = "SSO";
        description = ''Provider name on the button ("Sign in with …").'';
      };
      adminGroups = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Groups in the id_token's `groups` claim whose members are admins,
          re-read at every sign-in. Empty: the first person to sign in is.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    users.users.${user} = {
      isSystemUser = true;
      group = user;
      description = "openNutrition";
    };
    users.groups.${user} = {};

    services.postgresql = {
      enable = true;
      ensureDatabases = [user];
      ensureUsers = [
        {
          name = user;
          ensureDBOwnership = true;
        }
      ];
    };

    systemd.tmpfiles.rules = ["d ${cfg.uploadDir} 0700 ${user} ${user} - -"];

    systemd.services.opennutrition = {
      description = "openNutrition";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      requires = ["postgresql.target"];
      after = ["network-online.target" "postgresql.target"];
      unitConfig.RequiresMountsFor = cfg.uploadDir;

      environment =
        environment
        // {
          HOSTNAME = "127.0.0.1";
          PORT = toString cfg.port;
          APP_URL = "${
            if cfg.useACME
            then "https"
            else "http"
          }://${cfg.host}";
          AUTO_MIGRATE = "true";
          UPLOAD_DIR = cfg.uploadDir;
          # nginx below overwrites the headers this makes it believe.
          TRUST_PROXY = "true";

          LOCAL_SIGNUP = "false";
          OIDC_ISSUER = cfg.oidc.issuer;
          OIDC_CLIENT_ID = cfg.oidc.clientId;
          OIDC_NAME = cfg.oidc.name;
          OIDC_ADMIN_GROUPS = lib.concatStringsSep "," cfg.oidc.adminGroups;
        }
        // cfg.extraEnvironment;

      serviceConfig =
        hardening
        // {
          ExecStart = lib.getExe cfg.package;
          # The first database query applies pending migrations, and the health
          # check makes one. Waiting for it means a failed migration fails the
          # unit, and that the import below never migrates at the same time.
          ExecStartPost = "${lib.getExe pkgs.curl} -sSf -o /dev/null --retry 60 --retry-delay 1 --retry-all-errors http://127.0.0.1:${toString cfg.port}/api/v1/health";
          EnvironmentFile = cfg.environmentFile;
          User = user;
          Group = user;
          Restart = "on-failure";
          RestartSec = 5;
          ReadWritePaths = [cfg.uploadDir];
          SocketBindAllow = ["tcp:${toString cfg.port}"];
          SocketBindDeny = ["any"];
          MemoryMax = "1G";
          TasksMax = 128;
        };
    };

    # About 13,000 foods, a minute or two the first time. Type=exec so a
    # nixos-rebuild doesn't wait for it; the app works meanwhile.
    systemd.services.opennutrition-import-foods = {
      description = "Load food databases into openNutrition";
      wantedBy = ["multi-user.target"];
      requires = ["postgresql.target"];
      after = ["opennutrition.service" "postgresql.target"];
      inherit environment;
      serviceConfig =
        hardening
        // {
          Type = "exec";
          User = user;
          Group = user;
          StateDirectory = "opennutrition-import";
          MemoryMax = "2G";
        };
      script = ''
        want=${lib.escapeShellArg (lib.concatStringsSep " " (["${cfg.package}"] ++ map toString cfg.foods))}
        stamp="$STATE_DIRECTORY/loaded"
        if [ "$(cat "$stamp" 2>/dev/null)" = "$want" ]; then
          echo "already loaded"
          exit 0
        fi
        ${cfg.package}/bin/opennutrition-import-foods ${lib.escapeShellArgs cfg.foods}
        echo "$want" > "$stamp"
      '';
    };

    services.nginx = {
      enable = true;
      virtualHosts.${cfg.host} = {
        forceSSL = cfg.useACME;
        enableACME = cfg.useACME;
        acmeRoot =
          if cfg.useACME
          then null
          else "/var/lib/acme/acme-challenge";
        http2 = true;
        locations."/" = {
          proxyPass = "http://127.0.0.1:${toString cfg.port}";
          # Off for the reason opengym.nix gives: it would append to a
          # client-sent X-Forwarded-For, and the rate limits key on the first entry.
          recommendedProxySettings = false;
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host;
            proxy_set_header CF-Connecting-IP "";
            # Meal photos: the app itself refuses above 10 MB.
            client_max_body_size 12M;
            # Photo analysis and recipe imports can take a while.
            proxy_read_timeout 180s;
          '';
        };
      };
    };
  };
}
