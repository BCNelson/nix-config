# Foreman: agent-driven workflow engine (pkgs/foreman, design in
# pkgs/foreman/DESIGN.md).
#
# Two units share one config file (written from these options) and one
# PostgreSQL database reached by peer auth over the unix socket:
#   foreman.service         API, web UI, OIDC login, MCP, engine loop
#   foreman-worker.service  claims tasks and runs them in environments
# Secrets never enter the Nix store or the config file: every *File option is
# passed in with LoadCredential and the config names the credential.
#
# Exercised end to end by pkgs/foreman/nixos-test.nix.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.bcnelson.foreman;
  inherit (lib) mkEnableOption mkOption mkIf types;
  # Unix user, postgres role and database share the name: peer auth maps the
  # first to the second, and ensureDBOwnership needs the last two equal.
  db = "foreman";
  home = "/var/lib/foreman";

  baseUrl =
    if cfg.baseUrl != null
    then cfg.baseUrl
    else if cfg.host != null
    then "https://${cfg.host}"
    else "http://127.0.0.1:${toString cfg.port}";

  # name -> path for LoadCredential. Credential names are what the config
  # file refers to (relative paths resolve in $CREDENTIALS_DIRECTORY).
  credentials =
    lib.mapAttrs' (n: c: lib.nameValuePair "connection-${n}" c.tokenFile)
    (lib.filterAttrs (_: c: c.tokenFile != null) cfg.connections)
    // lib.mapAttrs' (n: w: lib.nameValuePair "webhook-${n}" w.secretFile) cfg.webhooks
    // lib.optionalAttrs cfg.oidc.enable {oidc-client-secret = cfg.oidc.clientSecretFile;};
  loadCredential = lib.mapAttrsToList (n: p: "${n}:${toString p}") credentials;

  basePackages = [pkgs.bashInteractive pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gnused pkgs.git pkgs.cacert];

  localPath = name: env:
    pkgs.buildEnv {
      name = "foreman-env-${name}";
      paths = lib.optionals env.includeBase basePackages ++ env.packages;
      pathsToLink = ["/bin" "/share" "/etc"];
    };

  image = name: env:
    pkgs.dockerTools.buildLayeredImage {
      name = "localhost/foreman-env-${name}";
      contents = lib.optionals env.includeBase basePackages ++ [pkgs.bashInteractive pkgs.coreutils] ++ env.packages;
      extraCommands = "mkdir -m 1777 -p tmp workspace";
      config = {
        Env = [
          "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
          "PATH=/bin"
          "LANG=C.UTF-8"
        ];
        WorkingDir = "/workspace";
      };
    };

  renderEnv = name: env:
    lib.filterAttrs (_: v: v != null) {
      inherit (env) backend env network memory cpus;
    }
    // (
      if env.backend == "local"
      then {path = ["${localPath name env}/bin"];}
      else let
        img = image name env;
      in {
        image = "${img.imageName}:${img.imageTag}";
        image_archive = "${img}";
      }
    );

  configJson = lib.filterAttrs (_: v: v != null) {
    base_url = baseUrl;
    connections =
      lib.mapAttrs (n: c:
        lib.filterAttrs (_: v: v != null) {
          inherit (c) kind url env headers audience;
          wire_api = c.wireApi;
          token_file =
            if c.tokenFile != null
            then "connection-${n}"
            else null;
        })
      cfg.connections;
    environments = lib.mapAttrs renderEnv cfg.environments;
    webhooks =
      lib.mapAttrs (n: w: {
        inherit (w) kind;
        secret_file = "webhook-${n}";
      })
      cfg.webhooks;
    notify =
      if cfg.notifyConnection != null
      then {ntfy = cfg.notifyConnection;}
      else null;
    oidc =
      if cfg.oidc.enable
      then
        lib.filterAttrs (_: v: v != null) {
          inherit (cfg.oidc) issuer;
          client_id = cfg.oidc.clientId;
          client_secret_file = "oidc-client-secret";
          groups_claim = cfg.oidc.groupsClaim;
          admin_group = cfg.oidc.adminGroup;
          operator_group = cfg.oidc.operatorGroup;
          viewer_group = cfg.oidc.viewerGroup;
        }
      else null;
    issuer =
      if cfg.issuer.enable
      then {
        key_file = "${home}/issuer/signing-key.pem";
        inherit (cfg.issuer) ttl;
      }
      else null;
    trusted_issuers =
      lib.mapAttrsToList (name: t: {
        inherit name;
        inherit (t) issuer audience claims scopes;
      })
      cfg.trustedIssuers;
    worker = {
      inherit (cfg.worker) tags slots;
      workspaces_dir = "${home}/workspaces";
      default_environment = cfg.worker.defaultEnvironment;
      podman = "${pkgs.podman}/bin/podman";
      keep_workspaces = cfg.worker.keepWorkspaces;
    };
  };
  configFile = pkgs.writeText "foreman.json" (builtins.toJSON configJson);

  commonEnv = {
    FOREMAN_CONFIG = toString configFile;
    FOREMAN_DATABASE_URL = "postgres:///${db}?host=/run/postgresql&user=${db}";
    FOREMAN_LOG = cfg.logLevel;
  };

  hardening = {
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectControlGroups = true;
    LockPersonality = true;
    RestrictRealtime = true;
    SystemCallArchitectures = "native";
  };

  workerPath = [pkgs.bash pkgs.coreutils pkgs.git pkgs.procps pkgs.nix] ++ lib.optional cfg.podman.enable pkgs.podman ++ cfg.worker.path;

  connectionType = types.submodule {
    options = {
      kind = mkOption {
        type = types.enum ["forgejo" "github" "ntfy" "http" "anthropic" "openai" "gemini" "ollama" "openrouter" "openai_compat"];
      };
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      tokenFile = mkOption {
        type = types.nullOr (types.either types.path types.str);
        default = null;
        description = "File with the token / API key (e.g. an agenix path); passed with LoadCredential.";
      };
      env = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "CLAUDE_CODE_OAUTH_TOKEN";
        description = "For agent credentials: the variable the secret is exported as (CODEX_AUTH_JSON writes ~/.codex/auth.json).";
      };
      headers = mkOption {
        type = types.attrsOf types.str;
        default = {};
      };
      wireApi = mkOption {
        type = types.nullOr (types.enum ["responses" "chat"]);
        default = null;
        description = "For Codex through this connection's url: the provider's wire API (null = responses).";
      };
      audience = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Forge connections: the audience of a Forgejo Authorized Integration (Generic JWT) trusting foreman's issuer; steps then authenticate with short-lived JWTs foreman signs instead of a stored token. Needs `issuer.enable`.";
      };
    };
  };

  environmentType = types.submodule {
    options = {
      backend = mkOption {
        type = types.enum ["local" "podman"];
        default = "local";
        description = "local: a process on the host confined by the worker unit; podman: a rootless container from a Nix-built image.";
      };
      packages = mkOption {
        type = types.listOf types.package;
        default = [];
      };
      includeBase = mkOption {
        type = types.bool;
        default = true;
        description = "Include the base tools (bash, coreutils, git, grep/sed/find, CA certs). Images always get bash and coreutils.";
      };
      env = mkOption {
        type = types.attrsOf types.str;
        default = {};
      };
      network = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "podman --network (none, pasta, host, ...).";
      };
      memory = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      cpus = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
    };
  };
in {
  options.services.bcnelson.foreman = {
    enable = mkEnableOption "the foreman workflow engine";

    package = mkOption {
      type = types.package;
      default = pkgs.foreman;
      defaultText = lib.literalExpression "pkgs.foreman";
    };

    port = mkOption {
      type = types.port;
      default = 8470;
      description = "Loopback port the API server listens on.";
    };

    host = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "foreman.h.b.nel.family";
      description = "nginx vhost to serve foreman on, or null for none.";
    };

    publicVhost = mkOption {
      type = types.bool;
      default = false;
      description = "Serve the vhost to everyone (it has its own auth); false keeps it LAN/tailnet-only.";
    };

    baseUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Public URL (links, OIDC redirect, agent MCP). Defaults to https://<host>.";
    };

    logLevel = mkOption {
      type = types.str;
      default = "info";
    };

    uid = mkOption {
      type = types.int;
      default = 1012;
      description = ''
        Fixed uid (rootless Podman's runtime dir is /run/user/<uid>). Must
        match the account's real uid: NixOS never renumbers an existing user,
        so on a host where it already exists set this to that uid.
      '';
    };

    workflows = mkOption {
      type = types.listOf (types.either types.path types.str);
      default = [];
      description = "Workflow YAML files or directories registered at every start (unchanged specs keep their version).";
    };

    connections = mkOption {
      type = types.attrsOf connectionType;
      default = {};
    };

    environments = mkOption {
      type = types.attrsOf environmentType;
      default = {};
      description = "Named sandbox environments. `local` always exists.";
    };

    webhooks = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          # bearer: the secret sent as `Authorization: Bearer <secret>`, for
          # senders that can't sign the body (Alertmanager, Cadence).
          kind = mkOption {type = types.enum ["hmac_forgejo" "hmac_github" "bearer"];};
          secretFile = mkOption {type = types.either types.path types.str;};
        };
      });
      default = {};
      description = "Webhooks at /hooks/<workflow>: HMAC-signed forge webhooks, or a shared bearer secret.";
    };

    notifyConnection = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "ntfy connection the engine uses for approvals and failures.";
    };

    oidc = {
      enable = mkEnableOption "OIDC login for the web UI";
      issuer = mkOption {
        type = types.str;
        default = "";
      };
      clientId = mkOption {
        type = types.str;
        default = "foreman";
      };
      clientSecretFile = mkOption {
        type = types.either types.path types.str;
        default = "";
      };
      groupsClaim = mkOption {
        type = types.str;
        default = "groups";
      };
      adminGroup = mkOption {
        type = types.str;
        default = "foreman_admins";
      };
      operatorGroup = mkOption {
        type = types.str;
        default = "foreman_operators";
      };
      viewerGroup = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
    };

    worker = {
      enable = mkOption {
        type = types.bool;
        default = true;
      };
      slots = mkOption {
        type = types.ints.positive;
        default = 4;
      };
      tags = mkOption {
        type = types.listOf types.str;
        default = ["default"];
      };
      defaultEnvironment = mkOption {
        type = types.str;
        default = "local";
      };
      keepWorkspaces = mkOption {
        type = types.str;
        default = "1d";
      };
      memoryMax = mkOption {
        type = types.str;
        default = "16G";
        description = "Cap for foreman and everything it runs (agents, builds, containers).";
      };
      path = mkOption {
        type = types.listOf types.package;
        default = [];
        description = "Extra packages on the worker's own PATH.";
      };
    };

    podman.enable = mkEnableOption "rootless Podman for the foreman user (needed by podman environments)";

    issuer = {
      enable = mkEnableOption "foreman as a JWT issuer (/.well-known/openid-configuration + JWKS at baseUrl), for Forgejo Authorized Integrations";
      ttl = mkOption {
        type = types.str;
        default = "10m";
        description = "Lifetime of the JWTs foreman mints for steps.";
      };
    };

    trustedIssuers = mkOption {
      description = ''
        External OIDC issuers whose JWTs foreman accepts as API bearer tokens,
        e.g. Forgejo Actions' ID tokens, so CI can trigger a workflow with no
        stored foreman token. A token must be signed by the issuer (checked
        against the JWKS from its discovery document), be for `audience`, and
        match every `claims` rule; it then acts as `oidc:<name>` with exactly
        `scopes`.
      '';
      default = {};
      type = types.attrsOf (types.submodule {
        options = {
          issuer = mkOption {
            type = types.str;
            description = "The `iss` claim; discovery is fetched from `<issuer>/.well-known/openid-configuration`.";
          };
          audience = mkOption {
            type = types.str;
            description = "Required `aud`.";
          };
          claims = mkOption {
            type = types.attrsOf (types.either types.str (types.listOf types.str));
            default = {};
            description = "Claim -> required value or list of allowed values (`*` globs). Non-string claims compare as JSON text.";
          };
          scopes = mkOption {
            type = types.listOf types.str;
            description = "Scopes the token gets, e.g. `workflow:flake-bump-fix:trigger`.";
          };
        };
      });
    };

    backup = {
      dir = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Directory for daily pg_dump backups, or null to skip them.";
      };
      keep = mkOption {
        type = types.ints.positive;
        default = 14;
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.podman.enable || lib.all (e: e.backend != "podman") (lib.attrValues cfg.environments);
        message = "services.bcnelson.foreman: a podman environment needs podman.enable = true.";
      }
      {
        assertion = cfg.notifyConnection == null || (cfg.connections ? ${cfg.notifyConnection});
        message = "services.bcnelson.foreman.notifyConnection names an unknown connection.";
      }
      {
        assertion = cfg.issuer.enable || lib.all (c: c.audience == null) (lib.attrValues cfg.connections);
        message = "services.bcnelson.foreman: a connection with `audience` needs issuer.enable = true.";
      }
      {
        assertion = !cfg.oidc.enable || (cfg.oidc.issuer != "" && cfg.oidc.clientSecretFile != "");
        message = "services.bcnelson.foreman.oidc needs issuer and clientSecretFile.";
      }
    ];

    users = {
      users.foreman = {
        isSystemUser = true;
        # The subuid/subgid range rootless Podman needs (system users don't
        # get one by default).
        autoSubUidGidRange = cfg.podman.enable;
        inherit (cfg) uid;
        group = "foreman";
        inherit home;
        createHome = true;
        shell = "${pkgs.shadow}/bin/nologin";
        # The user manager provides /run/user/<uid> for rootless Podman.
        linger = cfg.podman.enable;
      };
      groups.foreman = {};
    };

    virtualisation.podman.enable = mkIf cfg.podman.enable true;

    environment.systemPackages = [cfg.package];

    services = {
      postgresql = {
        ensureDatabases = [db];
        ensureUsers = [
          {
            name = db;
            ensureDBOwnership = true;
          }
        ];
      };

      nginx.virtualHosts = mkIf (cfg.host != null) {
        ${cfg.host} = {
          forceSSL = true;
          enableACME = true;
          acmeRoot = null;
          extraConfig = lib.optionalString (!cfg.publicVhost) ''
            allow 100.64.0.0/10;
            allow fd7a:115c:a1e0::/48;
            allow 192.168.0.0/16;
            deny all;
          '';
          # Issuer metadata and public keys must be reachable by the forge
          # (Forgejo fetches them from wherever it runs), even when the rest
          # of the vhost is LAN/tailnet-only. They contain nothing secret.
          locations."/.well-known/" = mkIf cfg.issuer.enable {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";
            extraConfig = "allow all;";
          };
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";
            # SSE log streams and long MCP waits: no buffering, long reads.
            extraConfig = ''
              proxy_buffering off;
              proxy_read_timeout 3600s;
              client_max_body_size 16m;
            '';
          };
        };
      };

      bcnelson.checks.foreman = {
        description = "foreman API is up and its schema is migrated";
        runtimeInputs = [pkgs.curl];
        script = ''
          curl -fsS -m 10 http://127.0.0.1:${toString cfg.port}/readyz
        '';
        alert = {
          severity = "warning";
          summary = "foreman is not ready";
          description = "GET /readyz failed on {{ $labels.instance }}: check `journalctl -u foreman`.";
        };
      };
    };

    systemd = {
      slices.foreman = {
        description = "foreman (server, worker and everything it runs)";
        sliceConfig = {
          MemoryHigh = cfg.worker.memoryMax;
          MemoryMax = cfg.worker.memoryMax;
          CPUWeight = 50;
          IOWeight = 50;
        };
      };

      services = {
        foreman = {
          description = "Foreman workflow engine (API, UI, MCP, engine)";
          wantedBy = ["multi-user.target"];
          # postgresql.target includes postgresql-setup, which creates the role.
          requires = ["postgresql.target"];
          after = ["postgresql.target" "network-online.target"];
          wants = ["network-online.target"];
          environment =
            commonEnv
            // {
              FOREMAN_LISTEN = "127.0.0.1:${toString cfg.port}";
            }
            // lib.optionalAttrs (cfg.workflows != []) {
              # Interpolate path values rather than toString them: "${p}" copies
              # the directory into the store and gives the string context, so it
              # lands in the system closure. toString yields a bare string; the
              # flake-source path it names existed only while something else
              # (flake-utils-plus's registry pin of `self`) happened to keep the
              # source alive, and foreman crash-looped once that went away.
              FOREMAN_WORKFLOWS =
                lib.concatMapStringsSep ":" (p:
                  if builtins.isPath p
                  then "${p}"
                  else p)
                cfg.workflows;
            };
          serviceConfig =
            hardening
            // {
              ExecStart = "${lib.getExe cfg.package} serve";
              User = "foreman";
              Group = "foreman";
              Slice = "foreman.slice";
              Restart = "on-failure";
              RestartSec = 5;
              UMask = "0077";
              LoadCredential = loadCredential;
              ProtectSystem = "strict";
              # The issuer's signing key is created here on first start.
              ReadWritePaths = ["${home}/issuer"];
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              NoNewPrivileges = true;
              CapabilityBoundingSet = [""];
              RestrictSUIDSGID = true;
              ProtectProc = "invisible";
              ProcSubset = "pid";
              RestrictNamespaces = true;
              RemoveIPC = true;
              MemoryDenyWriteExecute = true;
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
              SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
            };
        };

        foreman-worker = mkIf cfg.worker.enable {
          # With podman environments, crun needs a /proc and /sys without
          # overmounts (the kernel refuses a fresh procfs in a user namespace
          # when /proc has masked paths: ProtectKernelLogs masks /proc/kmsg,
          # ProtectKernelTunables /proc/sys), a writable /sys/fs/cgroup for the
          # container cgroups, and its own namespaces. The containers, the
          # slice and ProtectSystem do the confining instead.
          description = "Foreman worker (runs steps and agents)";
          wantedBy = ["multi-user.target"];
          requires = ["postgresql.target"] ++ lib.optional cfg.podman.enable "user@${toString cfg.uid}.service";
          after = ["postgresql.target" "foreman.service" "network-online.target"] ++ lib.optional cfg.podman.enable "user@${toString cfg.uid}.service";
          wants = ["network-online.target"];
          environment =
            commonEnv
            // {
              # /run/wrappers first: rootless Podman needs the setuid newuidmap.
              PATH = lib.mkForce "/run/wrappers/bin:${lib.makeBinPath workerPath}";
            }
            // lib.optionalAttrs cfg.podman.enable {
              XDG_RUNTIME_DIR = "/run/user/${toString cfg.uid}";
            };
          serviceConfig =
            lib.optionalAttrs (!cfg.podman.enable) hardening
            // {
              # The server migrates too; whichever starts first does it (sqlx
              # serializes concurrent migrators). The worker must not claim
              # tasks before the schema exists.
              ExecStartPre =
                ["${lib.getExe cfg.package} migrate"]
                # Rootless Podman keeps a long-lived pause process holding its
                # user and mount namespaces, created from inside whichever
                # worker first ran a container. After a restart that
                # namespace still has the old worker's PrivateTmp, which
                # systemd has deleted: pasta's sandbox mount on /tmp then
                # fails with ENOENT and every container step breaks. `system
                # migrate` stops the pause process, so the next container
                # makes a fresh one in this worker's namespace.
                ++ lib.optional cfg.podman.enable "-${pkgs.podman}/bin/podman system migrate";
              ExecStart = "${lib.getExe cfg.package} worker";
              User = "foreman";
              Group = "foreman";
              Slice = "foreman.slice";
              Restart = "on-failure";
              RestartSec = 5;
              UMask = "0077";
              LoadCredential = loadCredential;
              # Steps write only under the foreman home (workspaces, podman
              # storage, agent HOMEs). Rootless Podman needs user namespaces
              # and the setuid newuidmap, so no NoNewPrivileges or namespace
              # restrictions here; containers and the slice do the confining.
              ProtectSystem = "strict";
              ReadWritePaths = [home];
              PrivateTmp = true;
              # SIGINT first: agent CLIs record the interrupted turn on it.
              KillSignal = "SIGINT";
              TimeoutStopSec = 30;
            };
        };

        foreman-db-backup = mkIf (cfg.backup.dir != null) {
          description = "Dump the foreman postgres DB for backup";
          after = ["postgresql.target" "foreman.service"];
          unitConfig.RequiresMountsFor = [cfg.backup.dir];
          path = [config.services.postgresql.package pkgs.coreutils pkgs.findutils];
          serviceConfig = {
            Type = "oneshot";
            User = "postgres";
            Group = "postgres";
            UMask = "0077";
          };
          script = ''
            set -euo pipefail
            ts="$(date +%Y%m%d-%H%M%S)"
            pg_dump -Fc -Z 9 -f "${cfg.backup.dir}/foreman-$ts.dump" ${db}
            ls -1t "${cfg.backup.dir}"/foreman-*.dump | tail -n +${toString (cfg.backup.keep + 1)} | xargs -r rm -f
          '';
        };
      };

      tmpfiles.rules =
        ["d ${home}/workspaces 0700 foreman foreman - -" "d ${home}/issuer 0700 foreman foreman - -"]
        ++ lib.optional (cfg.backup.dir != null) "d ${cfg.backup.dir} 0750 postgres postgres - -";

      timers.foreman-db-backup = mkIf (cfg.backup.dir != null) {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "*-*-* 03:40:00";
          Persistent = true;
        };
      };
    };
  };
}
