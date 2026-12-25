# CrowdSec: ban IPs for what they do (guessing credentials, scanning for
# vulnerable URLs, exploit probes), not for how fast they go.
#
# Started 2026-12-25 after a password spray against authentik (9,574 attempts
# from one IP on 2026-11-05) and constant ssh guessing on whiskey.
#
# Phase 1 -- simulation, nothing is enforced:
#   - settings.simulation.simulation = true: every scenario's alerts become
#     *simulated* decisions. A rule goes live by being listed in `exclusions`
#     (with global simulation on, exclusions are the live ones), so any rule
#     added later starts simulated until promoted.
#   - No firewall bouncer, which is what would actually drop traffic. The
#     IPsum/Spamhaus imports (./blocklists.py) are plain decisions that
#     simulation doesn't cover, so leaving the bouncer off is what keeps them
#     unenforced too.
#   - Local only: no Central API registration (online_client unset), so
#     nothing about our traffic or our attackers leaves the host. The hub is
#     still used to download rules.
#
# Review: `sudo cscli alerts list` (simulated ones are flagged), `sudo cscli
# decisions list`, `sudo crowdsec-replay` to run the rules over old logs.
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
  # 127.0.0.1:8080 (the default) sits next to vaultwarden's [::1]:8080 on
  # whiskey; it would bind, but two services on "8080" is a trap. 8099 is
  # almanac's on romeo (nixos/romeo/services/almanac.nix).
  lapiListen = "127.0.0.1:8111";
in {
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
      config.api.server.listen_uri = lapiListen;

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

  # crowdsec-setup writes the engine's credentials file (with the LAPI URL in
  # it) only once, when it's missing, so a later listen_uri change would leave
  # the engine talking to the old port. Keep the URL in step on every setup run.
  systemd.services.crowdsec-setup.postStart = ''
    creds=${cfg.settings.config.api.client.credentials_path}
    if [ -s "$creds" ]; then
      ${pkgs.gnused}/bin/sed -i 's|^url: .*|url: http://${lapiListen}|' "$creds"
    fi
  '';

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
