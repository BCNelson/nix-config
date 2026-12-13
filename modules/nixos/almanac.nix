# almanac: personal knowledge graph over MCP (pkgs/almanac).
#
# One service (HTTP + MCP, embedding worker, Deno sandbox sessions) on a
# PostgreSQL database reached by peer auth over the unix socket. pgvector and
# pg_trgm are created by almanac-db-setup as the postgres superuser, because
# pgvector is not a trusted extension. Secrets (the MCP bearer token, the LLM
# key) arrive through LoadCredential, never the store.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.bcnelson.almanac;
  inherit (lib) mkEnableOption mkOption mkIf types;
  # Unix user, postgres role and database share the name (peer auth).
  db = "almanac";
  stateDir = "/var/lib/almanac";
  psql = "${config.services.postgresql.package}/bin/psql";

  fsStores = lib.filterAttrs (_: st: st.kind == "fs") cfg.stores;
  paperlessStores = lib.filterAttrs (_: st: st.kind == "paperless") cfg.stores;
  # Store config for the server (src/stores.rs). Tokens are credentials,
  # named store-<name>, never paths into the store.
  storesJson = pkgs.writeText "almanac-stores.json" (builtins.toJSON (lib.mapAttrsToList (name: st:
    if st.kind == "fs"
    then {
      kind = "fs";
      inherit name;
      inherit (st) dir;
      pdftotext = "${pkgs.poppler-utils}/bin/pdftotext";
    }
    else {
      kind = "paperless";
      inherit name;
      inherit (st) url;
      public_url = st.publicUrl;
      token_credential = "store-${name}";
    })
  cfg.stores));
in {
  options.services.bcnelson.almanac = {
    enable = mkEnableOption "almanac, the personal knowledge graph";

    package = mkOption {
      type = types.package;
      default = pkgs.almanac;
      defaultText = lib.literalExpression "pkgs.almanac";
    };

    port = mkOption {
      type = types.port;
      default = 8099;
    };

    host = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "almanac.h.b.nel.family";
      description = "nginx vhost (LAN + tailnet only), or null for none.";
    };

    forwardAuthUser = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "$authentik_username";
      description = ''
        nginx variable holding the user name from a forward-auth subrequest on
        the vhost's "/" location (set it up on the host, e.g. with
        auth_request_set). It is passed as X-Authentik-Username, which lets the
        web UI and /api in without the bearer token. Null strips the header, so
        only the token works. /mcp is never behind forward auth.
      '';
    };

    tokenFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Bearer token MCP clients must present. Null leaves the endpoint open (testing only).";
    };

    catalogFiles = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Extra catalog JSON files ({traits, types}) merged over the bundled one.";
    };

    embedding = {
      ollamaUrl = mkOption {
        type = types.str;
        default = "http://127.0.0.1:11434";
      };
      model = mkOption {
        type = types.str;
        default = "nomic-embed-text";
        description = "Must produce 768 dimensions (the vector column); other sizes need a migration.";
      };
    };

    llm = {
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "OpenAI-compatible base URL (no /v1) for the librarian. Null disables ask/remember.";
      };
      keyFile = mkOption {
        type = types.nullOr types.path;
        default = null;
      };
      model = mkOption {
        type = types.str;
        default = "gemma4:12b";
      };
      extra = mkOption {
        type = types.attrsOf types.anything;
        default = {};
        example = {reasoning_effort = "none";};
        description = "Merged into every chat completion request.";
      };
    };

    stores = mkOption {
      default = {};
      description = ''
        Document stores, by name. Several can be used at once; each document
        node records which one holds its file. `fs` keeps plain files
        (content-addressed) in `dir`; `paperless` links a paperless-ngx
        instance through its REST API (search, OCR text, download, upload).
      '';
      type = types.attrsOf (types.submodule {
        options = {
          kind = mkOption {type = types.enum ["fs" "paperless"];};
          dir = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "fs: directory for the files (created, owned by almanac).";
          };
          url = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "paperless: base URL almanac talks to.";
          };
          publicUrl = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "paperless: base URL for links people open.";
          };
          tokenFile = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = "paperless: file with an API token (read through LoadCredential).";
          };
        };
      });
    };

    defaultStore = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Store that uploads go to when none is named.";
    };

    sandbox = {
      timeoutSecs = mkOption {
        type = types.ints.positive;
        default = 20;
      };
      memoryMb = mkOption {
        type = types.ints.positive;
        default = 256;
      };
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
    assertions =
      lib.mapAttrsToList (name: st: {
        assertion = st.dir != null;
        message = "services.bcnelson.almanac.stores.${name}: an fs store needs `dir`.";
      })
      fsStores
      ++ lib.mapAttrsToList (name: st: {
        assertion = st.url != null && st.tokenFile != null;
        message = "services.bcnelson.almanac.stores.${name}: a paperless store needs `url` and `tokenFile`.";
      })
      paperlessStores;

    users = {
      users.${db} = {
        isSystemUser = true;
        group = db;
        home = stateDir;
      };
      groups.${db} = {};
    };

    environment.systemPackages = [cfg.package];

    services = {
      postgresql = {
        enable = true;
        extensions = ps: [ps.pgvector];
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
          extraConfig = ''
            allow 100.64.0.0/10;
            allow fd7a:115c:a1e0::/48;
            allow 192.168.0.0/16;
            deny all;
          '';
          # The web UI and /api (forward auth on the host, if configured).
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";
            # ask/remember run a model, so allow long reads.
            extraConfig = ''
              proxy_set_header X-Authentik-Username ${
                if cfg.forwardAuthUser == null
                then "\"\""
                else cfg.forwardAuthUser
              };
              proxy_buffering off;
              proxy_read_timeout 900s;
              # Document uploads (the server caps them at 100 MB).
              client_max_body_size 110m;
            '';
          };
          # MCP for agents: bearer token only, never forward auth (agents
          # cannot do a browser login). Streams SSE.
          locations."/mcp" = {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";
            extraConfig = ''
              proxy_set_header X-Authentik-Username "";
              proxy_buffering off;
              proxy_read_timeout 900s;
              # upload_document carries the file base64-encoded.
              client_max_body_size 140m;
            '';
          };
        };
      };

      bcnelson.checks.almanac = {
        description = "almanac API is up and its database reachable";
        runtimeInputs = [pkgs.curl];
        script = ''
          curl -fsS -m 10 http://127.0.0.1:${toString cfg.port}/readyz
        '';
        alert = {
          severity = "warning";
          summary = "almanac is not ready";
          description = "GET /readyz failed on {{ $labels.instance }}: check `journalctl -u almanac`.";
        };
      };
    };

    systemd = {
      services = {
        almanac-db-setup = {
          description = "Create almanac's PostgreSQL extensions";
          requires = ["postgresql.target"];
          after = ["postgresql.target"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "postgres";
            Group = "postgres";
          };
          script = ''
            ${psql} -v ON_ERROR_STOP=1 -d ${db} -c 'CREATE EXTENSION IF NOT EXISTS vector; CREATE EXTENSION IF NOT EXISTS pg_trgm;'
          '';
        };

        almanac = {
          description = "almanac knowledge graph (HTTP, MCP, embedding worker, sandbox)";
          wantedBy = ["multi-user.target"];
          requires = ["postgresql.target" "almanac-db-setup.service"];
          after = ["postgresql.target" "almanac-db-setup.service" "network-online.target" "ollama.service"];
          wants = ["network-online.target"];
          environment =
            {
              ALMANAC_DATABASE_URL = "postgres:///${db}?host=/run/postgresql&user=${db}";
              ALMANAC_LISTEN = "127.0.0.1:${toString cfg.port}";
              ALMANAC_STATE_DIR = stateDir;
              ALMANAC_OLLAMA_URL = cfg.embedding.ollamaUrl;
              ALMANAC_EMBED_MODEL = cfg.embedding.model;
              ALMANAC_LLM_MODEL = cfg.llm.model;
              ALMANAC_LLM_EXTRA = builtins.toJSON cfg.llm.extra;
              ALMANAC_DENO = lib.getExe pkgs.deno;
              ALMANAC_RUN_TIMEOUT_SECS = toString cfg.sandbox.timeoutSecs;
              ALMANAC_SANDBOX_MEMORY_MB = toString cfg.sandbox.memoryMb;
              RUST_LOG = "info,sqlx=warn";
            }
            // lib.optionalAttrs (cfg.host != null) {ALMANAC_PUBLIC_HOST = cfg.host;}
            // lib.optionalAttrs (cfg.catalogFiles != []) {ALMANAC_CATALOG = lib.concatMapStringsSep ":" toString cfg.catalogFiles;}
            // lib.optionalAttrs (cfg.tokenFile != null) {ALMANAC_TOKEN_FILE = "%d/token";}
            // lib.optionalAttrs (cfg.llm.url != null) {ALMANAC_LLM_URL = cfg.llm.url;}
            // lib.optionalAttrs (cfg.llm.keyFile != null) {ALMANAC_LLM_KEY_FILE = "%d/llm-key";}
            // lib.optionalAttrs (cfg.stores != {}) {ALMANAC_STORES = toString storesJson;}
            // lib.optionalAttrs (cfg.defaultStore != null) {ALMANAC_DEFAULT_STORE = cfg.defaultStore;};
          unitConfig.RequiresMountsFor = lib.mapAttrsToList (_: st: st.dir) fsStores;
          serviceConfig = {
            ExecStart = "${lib.getExe cfg.package} serve";
            User = db;
            Group = db;
            Restart = "on-failure";
            RestartSec = 5;
            UMask = "0077";
            StateDirectory = "almanac";
            StateDirectoryMode = "0700";
            LoadCredential =
              lib.optional (cfg.tokenFile != null) "token:${toString cfg.tokenFile}"
              ++ lib.optional (cfg.llm.keyFile != null) "llm-key:${toString cfg.llm.keyFile}"
              ++ lib.mapAttrsToList (name: st: "store-${name}:${toString st.tokenFile}") paperlessStores;
            ReadWritePaths = lib.mapAttrsToList (_: st: st.dir) fsStores;
            # Sandbox sessions are Deno processes under this unit; they get
            # no permissions of their own, and the unit caps them all.
            MemoryMax = "4G";
            TasksMax = 512;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            NoNewPrivileges = true;
            CapabilityBoundingSet = [""];
            RestrictSUIDSGID = true;
            # Not ProcSubset=pid: V8 reads /proc/cpuinfo and friends.
            ProtectProc = "invisible";
            RestrictNamespaces = true;
            RemoveIPC = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectClock = true;
            ProtectHostname = true;
            ProtectControlGroups = true;
            LockPersonality = true;
            RestrictRealtime = true;
            SystemCallArchitectures = "native";
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
            # @resources stays allowed: V8 and tokio adjust thread priorities
            # and memory policy. V8 also allocates memory protection keys
            # (pkey_alloc) at startup, which @system-service lacks: without
            # them seccomp kills every Deno process with SIGSYS (found by the
            # VM test). Anything else denied fails with EPERM instead of a kill.
            SystemCallFilter = ["@system-service" "pkey_alloc" "pkey_free" "pkey_mprotect" "~@privileged"];
            SystemCallErrorNumber = "EPERM";
            # Not MemoryDenyWriteExecute: V8 (the Deno sandbox) JIT-compiles.
          };
        };

        almanac-db-backup = mkIf (cfg.backup.dir != null) {
          description = "Dump the almanac postgres DB for backup";
          after = ["postgresql.target" "almanac.service"];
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
            pg_dump -Fc -Z 9 -f "${cfg.backup.dir}/almanac-$ts.dump" ${db}
            ls -1t "${cfg.backup.dir}"/almanac-*.dump | tail -n +${toString (cfg.backup.keep + 1)} | xargs -r rm -f
          '';
        };
      };

      tmpfiles.rules =
        lib.optional (cfg.backup.dir != null) "d ${cfg.backup.dir} 0750 postgres postgres - -"
        ++ lib.mapAttrsToList (_: st: "d ${st.dir} 0750 ${db} ${db} - -") fsStores;

      timers.almanac-db-backup = mkIf (cfg.backup.dir != null) {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "*-*-* 03:50:00";
          Persistent = true;
        };
      };
    };
  };
}
