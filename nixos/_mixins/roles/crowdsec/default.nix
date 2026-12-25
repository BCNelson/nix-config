# CrowdSec: ban IPs for what they do (guessing credentials, scanning for
# vulnerable URLs, exploit probes), not for how fast they go.
#
# Started 2026-12-25 after a password spray against authentik (9,574 attempts
# from one IP on 2026-11-05) and constant ssh guessing on whiskey.
#
# One shared ban list: whiskey runs the central CrowdSec API (LAPI) and
# `services.bcnelson.crowdsec.central = true`; every other host runs only the
# engine (reads its own logs, sends alerts to whiskey) and a firewall bouncer
# that pulls the shared decisions from whiskey over the tailnet (ACL:
# tailscale-acl.hujson, romeo -> whiskey:8111). An IP caught on one host is
# dropped on all of them within the bouncer's poll interval (10s). If whiskey
# is unreachable, a bouncer keeps enforcing what it already has.
#
# What is enforced today:
#   - Rules: nothing. settings.simulation.simulation = true makes every
#     scenario's decision *simulated*, which bouncers ignore. A rule goes live
#     by being listed in `exclusions` (with global simulation on, exclusions
#     are the live ones), so any rule added later starts simulated.
#   - Blocklists: held. The IPsum/Spamhaus imports (./blocklists.py) are plain
#     decisions that simulation doesn't cover, so the bouncers skip them by
#     scenario name (`heldScenarios` below) until we promote them.
#   - Manual bans (`cscli decisions add`) are enforced everywhere.
#   - Local only: no Central API registration (online_client unset), so
#     nothing about our traffic or our attackers leaves our hosts. The hub is
#     still used to download rules.
#
# Review on whiskey: `sudo cscli alerts list` (simulated ones are flagged),
# `sudo cscli decisions list`, `sudo cscli machines list` / `bouncers list`,
# and `sudo crowdsec-replay` (any host) to run the rules over old logs.
{
  config,
  lib,
  pkgs,
  ...
}: let
  allow = import ./allowlist.nix;
  allowAll = allow.local ++ allow.known;
  allowFile = pkgs.writeText "crowdsec-allowlist.json" (builtins.toJSON allowAll);

  cfg = config.services.crowdsec;
  self = config.services.bcnelson.crowdsec;

  # 8080 (the default) sits next to vaultwarden's [::1]:8080 on whiskey; it
  # would bind, but two services on "8080" is a trap. 8099 is almanac's on
  # romeo (nixos/romeo/services/almanac.nix).
  lapiPort = 8111;
  # whiskey's tailnet address (tailscale-acl.hujson "whiskey").
  centralUrl = "http://100.89.15.100:${toString lapiPort}";
  localUrl = "http://127.0.0.1:${toString lapiPort}";

  # Imported blocklists the bouncers don't enforce yet. Promote a list by
  # removing it here (the reasons are the import's scenario names).
  heldScenarios = ["ipsum-level3" "spamhaus-drop"];

  # Each non-central host's engine logs in to whiskey as a machine and its
  # bouncer as a bouncer. Both credentials are generated secrets shared by the
  # two ends, so whiskey can register them and the host can present them.
  remoteSecrets = host: {
    "crowdsec-${host}-machine-password" = {
      rekeyFile = ../../../../secrets/store/shared/crowdsec_${host}_machine_password.age;
      generator.script = "alnum";
    };
    "crowdsec-${host}-bouncer-key" = {
      rekeyFile = ../../../../secrets/store/shared/crowdsec_${host}_bouncer_key.age;
      generator.script = "alnum";
    };
  };
  host = config.networking.hostName;
in {
  options.services.bcnelson.crowdsec = {
    central = lib.mkEnableOption "the central CrowdSec API that the other hosts report to";
    remotes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Hostnames (networking.hostName) of the hosts that use this central API.";
    };
  };

  config = lib.mkMerge [
    {
      services.crowdsec = {
        enable = true;

        # The crowdsec user reads nginx's logs through the nginx group
        # (/var/log/nginx is nginx:nginx 0750); the journal comes from
        # systemd-journal, which the module adds itself.
        extraGroups = lib.optional config.services.nginx.enable "nginx";
        readOnlyPaths = lib.optional config.services.nginx.enable "/var/log/nginx";

        hub.collections = [
          "crowdsecurity/linux" # syslog/journal parsing, GeoIP enrich, private-IP whitelist
          "crowdsecurity/sshd" # ssh brute force and user enumeration
          "crowdsecurity/nginx" # nginx log parser + base HTTP scenarios (probing, sensitive files, bad UAs, path traversal, ...)
          "crowdsecurity/http-cve" # probes for known CVEs (Log4Shell, ...)
        ];

        settings = {
          simulation = {
            simulation = true;
            # Promote a scenario by naming it here (e.g. "nelfamily/scanner-paths").
            exclusions = [];
          };

          acquisitions =
            [
              {
                source = "journalctl";
                journalctl_filter = ["_SYSTEMD_UNIT=sshd.service"];
                labels.type = "syslog";
              }
            ]
            ++ lib.optional config.services.nginx.enable {
              source = "file";
              filenames = ["/var/log/nginx/access.log" "/var/log/nginx/error.log"];
              labels.type = "nginx";
            };

          scenarios = import ./scenarios.nix;

          parsers.s02Enrich = [
            {
              name = "nelfamily/allowlist";
              description = "Never alert on local, tailnet, home or our own addresses";
              whitelist = {
                reason = "nel.family allowlist (nixos/_mixins/roles/crowdsec/allowlist.nix)";
                cidr = allowAll;
              };
            }
          ];

          # Ban length grows with the IP's history: 4h for a first offence, then
          # 4h more for each earlier decision on it (8h, 12h, ...), capped by
          # repeat offenders mostly being gone long before that matters.
          profiles = [
            {
              name = "nelfamily_ip_remediation";
              filters = ["Alert.Remediation == true && Alert.GetScope() == 'Ip'"];
              decisions = [
                {
                  type = "ban";
                  duration = "4h";
                }
              ];
              duration_expr = "Sprintf('%dh', (GetDecisionsCount(Alert.GetValue()) + 1) * 4)";
              on_success = "break";
            }
            {
              name = "default_range_remediation";
              filters = ["Alert.Remediation == true && Alert.GetScope() == 'Range'"];
              decisions = [
                {
                  type = "ban";
                  duration = "4h";
                }
              ];
              on_success = "break";
            }
          ];
        };
      };

      # The module only *reloads* crowdsec (SIGHUP) when its settings change,
      # and a reload doesn't start a newly added log source: on 2026-12-25 the
      # authentik journal was "spawned" but read nothing until a restart.
      # Restart instead when the sources or the API connection change (a
      # restart trigger wins over a reload trigger in switch-to-configuration).
      systemd.services.crowdsec.restartTriggers = [
        (builtins.toJSON cfg.settings.acquisitions)
        (builtins.toJSON cfg.settings.config.api)
      ];

      # The firewall bouncer: drops traffic from banned IPs before it reaches any
      # service (iptables on whiskey, nftables on romeo, picked by the module).
      services.crowdsec-firewall-bouncer = {
        enable = true;
        settings.scenarios_not_containing = heldScenarios;
      };
    }

    (lib.mkIf self.central {
      services.crowdsec.settings.config.api.server.listen_uri = "0.0.0.0:${toString lapiPort}";
      # Reachable from the tailnet only; the public interface stays closed.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [lapiPort];

      # crowdsec-setup writes the engine's credentials file (with the LAPI URL in
      # it) only once, when it's missing, so a later port change would leave the
      # engine talking to the old one. Keep the URL in step on every setup run.
      systemd.services.crowdsec-setup.postStart = ''
        creds=${cfg.settings.config.api.client.credentials_path}
        if [ -s "$creds" ]; then
          ${pkgs.gnused}/bin/sed -i 's|^url: .*|url: ${localUrl}|' "$creds"
        fi
      '';

      # The local bouncer registers itself (module default); point it at the
      # loopback address rather than 0.0.0.0.
      services.crowdsec-firewall-bouncer.settings.api_url = localUrl;

      age.secrets = lib.mkMerge (map remoteSecrets self.remotes);

      # Register every remote host's machine and bouncer with their shared
      # secrets, every time crowdsec starts. The machine is re-added with
      # --force, which also picks up a rotated password; a bouncer's key can't
      # be changed in place, so the bouncer is deleted and re-added. The remote
      # bouncer sees a failed poll or two while that happens and retries.
      systemd.services.crowdsec-register-remotes = {
        description = "Register remote CrowdSec machines and bouncers";
        after = ["crowdsec.service"];
        requires = ["crowdsec.service"];
        wantedBy = ["crowdsec.service"];
        path = [cfg.package pkgs.jq];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = cfg.user;
          Group = cfg.group;
          LoadCredential =
            lib.concatMap (h: [
              "${h}-password:${config.age.secrets."crowdsec-${h}-machine-password".path}"
              "${h}-bouncer:${config.age.secrets."crowdsec-${h}-bouncer-key".path}"
            ])
            self.remotes;
        };
        script =
          lib.concatMapStrings (h: ''
            cscli machines add ${h} --force --file /dev/null \
              --password "$(< "$CREDENTIALS_DIRECTORY/${h}-password")"
            key=$(< "$CREDENTIALS_DIRECTORY/${h}-bouncer")
            if cscli bouncers list -o json | jq -e '.[] | select(.name == "${h}-firewall")' >/dev/null; then
              cscli bouncers delete ${h}-firewall
            fi
            cscli bouncers add ${h}-firewall --key "$key" -o raw >/dev/null
          '')
          self.remotes;
      };

      # Daily import of IPsum (level 3) and Spamhaus DROP as 25h ban decisions.
      systemd.services.crowdsec-blocklists = {
        description = "Import IPsum and Spamhaus DROP into CrowdSec";
        after = ["crowdsec.service" "network-online.target"];
        wants = ["network-online.target"];
        requires = ["crowdsec.service"];
        startAt = "daily";
        path = [cfg.package];
        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          Group = cfg.group;
          # Spread the fetch so the hosts don't hit both sources at the same second.
          RandomizedDelaySec = "1h";
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./blocklists.py} ${allowFile}";
        };
      };
      systemd.timers.crowdsec-blocklists.timerConfig.Persistent = true;
    })

    (lib.mkIf (!self.central) {
      age.secrets = remoteSecrets host;
      age-template.files.crowdsec-lapi-credentials = {
        vars.PASSWORD = config.age.secrets."crowdsec-${host}-machine-password".path;
        content = ''
          url: ${centralUrl}
          login: ${host}
          password: $PASSWORD
        '';
        owner = cfg.user;
        inherit (cfg) group;
        mode = "0400";
      };

      services.crowdsec.settings.config.api = {
        server.enable = false;
        client.credentials_path = config.age-template.files.crowdsec-lapi-credentials.path;
      };

      services.crowdsec-firewall-bouncer = {
        registerBouncer.enable = false;
        secrets.apiKeyPath = config.age.secrets."crowdsec-${host}-bouncer-key".path;
        settings.api_url = "${centralUrl}/";
      };

      # Both talk to whiskey over the tailnet.
      systemd.services.crowdsec = {
        after = ["tailscaled.service"];
        wants = ["tailscaled.service"];
      };
      # The bouncer exits if it can't reach the API when it starts (tailnet not
      # up yet, whiskey rebooting) and the module doesn't restart it, so it
      # would stay down until the next switch. Its rules are flushed when it
      # stops, so keep trying.
      systemd.services.crowdsec-firewall-bouncer = {
        after = ["tailscaled.service"];
        wants = ["tailscaled.service"];
        serviceConfig = {
          Restart = "always";
          RestartSec = 30;
        };
        unitConfig.StartLimitIntervalSec = 0;
      };
    })

    {
      # Run the rules over old logs without touching the live engine:
      #   sudo crowdsec-replay /var/log/nginx/access.log.7.gz [nginx]
      # It uses a throwaway copy of the config with its own SQLite database and
      # prints the alerts each scenario would have raised.
      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "crowdsec-replay";
          runtimeInputs = [cfg.package pkgs.gzip pkgs.coreutils pkgs.yq-go];
          text = ''
            log=''${1:?usage: crowdsec-replay <logfile[.gz]> [type, default nginx]}
            type=''${2:-nginx}
            work=$(mktemp -d)
            trap 'rm -rf "$work"' EXIT
            # Same rules, hub and data files (scenario word lists, GeoIP), but a
            # private copy: the live database is left out and -no-api means
            # nothing is pushed to the live engine.
            cp -rL ${cfg.settings.config.config_paths.config_dir} "$work/etc"
            cp -rL ${cfg.settings.config.config_paths.data_dir} "$work/data"
            rm -f "$work"/data/crowdsec.db*
            # The module layers our settings over the stock config.yaml as
            # config.yaml.local, so the overrides go there or they'd lose.
            yq -i '
              .config_paths.config_dir = "'"$work"'/etc" |
              .config_paths.data_dir = "'"$work"'/data" |
              .db_config.db_path = "'"$work"'/data/replay.db" |
              .prometheus.enabled = false
            ' "$work/etc/config.yaml.local"
            zcat -f "$log" > "$work/input.log"
            # Each triggered scenario logs "Ip <x> performed '<scenario>' (...)".
            crowdsec -c "$work/etc/config.yaml" -dsn "file://$work/input.log" -type "$type" -no-api 2>&1 \
              | grep -E "performed '" | sed -E 's/.*msg="?//; s/"$//' | sort | uniq -c | sort -rn \
              || echo "no scenario triggered"
          '';
        })
      ];
    }
  ];
}
