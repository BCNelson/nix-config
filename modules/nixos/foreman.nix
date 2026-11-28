# Foreman: agent-driven workflow engine (pkgs/foreman, design in
# pkgs/foreman/DESIGN.md).
#
# M0 runs only the API server: health, readiness and version endpoints, with
# its schema in a local PostgreSQL database reached by peer auth over the
# unix socket. The worker unit, the Podman sandbox user and OIDC are added
# here as their milestones land. Until auth exists (M1), the server binds
# loopback only and the vhost is LAN/tailnet-only.
#
# pkgs/foreman/nixos-test.nix exercises the same service shape.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.bcnelson.foreman;
  # Unix user, postgres role and database share the name: peer auth maps the
  # first to the second, and ensureDBOwnership needs the last two equal.
  db = "foreman";
  inherit (lib) mkEnableOption mkOption mkIf types;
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
      description = "nginx vhost to serve foreman on (LAN and tailnet only), or null for none.";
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
        description = "How many dumps to keep; snapshots/borg hold the longer history.";
      };
    };
  };

  config = mkIf cfg.enable {
    users = {
      users.foreman = {
        isSystemUser = true;
        group = "foreman";
      };
      groups.foreman = {};
    };

    environment.systemPackages = [cfg.package];

    services = {
      # Peer auth: the foreman unix user owns the foreman database.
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
          # No auth in M0: LAN and tailnet only.
          extraConfig = ''
            allow 100.64.0.0/10;
            allow fd7a:115c:a1e0::/48;
            allow 192.168.0.0/16;
            deny all;
          '';
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";
            # Run logs will stream over SSE; don't buffer them.
            extraConfig = ''
              proxy_buffering off;
              proxy_read_timeout 3600s;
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
      services.foreman = {
        description = "Foreman workflow engine (API server)";
        wantedBy = ["multi-user.target"];
        # postgresql.target includes postgresql-setup, which creates the role.
        requires = ["postgresql.target"];
        after = ["postgresql.target" "network.target"];
        environment = {
          FOREMAN_LISTEN = "127.0.0.1:${toString cfg.port}";
          FOREMAN_DATABASE_URL = "postgres:///${db}?host=/run/postgresql&user=${db}";
        };
        serviceConfig = {
          ExecStart = "${lib.getExe cfg.package} serve";
          User = "foreman";
          Group = "foreman";
          Restart = "on-failure";
          RestartSec = 5;
          UMask = "0077";

          # The server only talks to postgres over its socket and listens on
          # loopback; it keeps no files of its own.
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
          ProcSubset = "pid";
          RestrictNamespaces = true;
          LockPersonality = true;
          RestrictRealtime = true;
          RemoveIPC = true;
          MemoryDenyWriteExecute = true;
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
          SystemCallArchitectures = "native";
          SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
        };
      };

      tmpfiles.rules = mkIf (cfg.backup.dir != null) [
        "d ${cfg.backup.dir} 0750 postgres postgres - -"
      ];

      services.foreman-db-backup = mkIf (cfg.backup.dir != null) {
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
