{ config, lib, outputs, ... }:

# Prometheus alert rules -> Alertmanager -> alertmanager-ntfy -> ntfy.sh, on
# the same topic as the startup notifications.
#
# Two kinds of rules:
#   - core rules below, over node-exporter metrics from every scraped host;
#   - one Failing/Stale pair per custom check (modules/nixos/checks), defined
#     on the host that runs the check and collected here.

let
  hostname = config.networking.hostName;

  # Reading another host's checkAlertRules evaluates that host's config as
  # part of whiskey's, so a host that fails to evaluate fails whiskey too. CI
  # evaluates every host anyway. The ISOs are skipped: they never run checks.
  otherHosts = lib.filterAttrs
    (name: _: name != hostname && !lib.hasPrefix "iso_" name)
    outputs.nixosConfigurations;
  checkRules = lib.filterAttrs (_: rules: rules != [ ])
    (lib.mapAttrs (_: host: host.config.services.bcnelson.checkAlertRules) otherHosts
      // { ${hostname} = config.services.bcnelson.checkAlertRules; });

  scrapedHosts = lib.concatMap
    (job: map (sc: sc.labels.host or null) (job.static_configs or [ ]))
    config.services.prometheus.scrapeConfigs;

  # Hosts whose auto-update reboots them. A planned reboot can take 10-15
  # minutes (vor-2: ZFS pools, slow reactivation), so these get a longer
  # HostDown window instead of paging on every kernel-changing update.
  rebootHosts = lib.attrNames (lib.filterAttrs
    (_: host: host.config.services.bcnelson.autoUpdate.reboot or false)
    (otherHosts // { ${hostname} = { inherit config; }; }));
  rebootHostRegex = lib.concatStringsSep "|" rebootHosts;

  # Not 9095: that is Loki's gRPC port.
  ntfyPort = 9098;

  # ZFS alerts never fire just because a host was down. Snapshot ages are
  # ignored while the dataset's host, or the host it replicates from, is down
  # and for this long after it is back: sanoid's next hourly run plus the next
  # syncoid copy, with room to spare. Past that a dataset that is still behind
  # is a real problem (and alerts after the rule's own `for`).
  downtimeGrace = "2h";
  downtimeGraceSeconds = 7200;

  # Which host each received dataset comes from, read off every host's syncoid
  # commands: a pull names the remote source, a push the remote target. Both
  # sides are given as [user@]address:dataset, and the address is mapped to a
  # flake host through the scrape targets. Local copies need no entry: their
  # source is the host itself.
  addrToHost = lib.listToAttrs (lib.concatMap
    (job: lib.concatMap
      (sc: map (t: lib.nameValuePair (lib.head (lib.splitString ":" t)) sc.labels.host)
        (lib.optionals (sc ? labels.host) sc.targets))
      (job.static_configs or [ ]))
    config.services.prometheus.scrapeConfigs);
  parseRemote = s:
    let m = builtins.match "([^@/:]+@)?([^@/:]+):(.+)" s;
    in if m == null then null else { addr = builtins.elemAt m 1; dataset = builtins.elemAt m 2; };
  lookupHost = addr: addrToHost.${addr} or (throw
    "syncoid replicates with ${addr}, which no scrape target in nixos/whiskey/services/monitoring.nix has; add the host there so its ZFS alerts can tell downtime from failure.");
  replications = lib.concatLists (lib.mapAttrsToList
    (host: hostCfg:
      lib.optionals hostCfg.config.services.syncoid.enable (lib.concatMap
        (cmd:
          let src = parseRemote cmd.source; dst = parseRemote cmd.target;
          in
          if src != null && dst == null then [{ inherit host; dataset = cmd.target; source_host = lookupHost src.addr; }]
          else if dst != null && src == null then [{ host = lookupHost dst.addr; inherit (dst) dataset; source_host = host; }]
          else [ ])
        (lib.attrValues hostCfg.config.services.syncoid.commands)))
    (otherHosts // { ${hostname} = { inherit config; }; }));

  downtimeRules = [
    {
      # Present (per host) while a host is down, or was down or rebooted
      # within the grace period. The boot time catches a reboot quick enough
      # to fall between two scrapes.
      record = "host:recently_down";
      expr = ''max by (host) ((min_over_time(up{host!=""}[${downtimeGrace}]) == 0) or ((time() - node_boot_time_seconds{host!=""}) < ${toString downtimeGraceSeconds}))'';
    }
  ] ++ map
    (r: {
      record = "zfs_replication_source";
      expr = "vector(1)";
      labels = r;
    })
    replications;

  coreRules = [
    {
      alert = "HostDown";
      expr = ''up{host!="", host!~"${rebootHostRegex}"} == 0'';
      for = "5m";
      labels.severity = "critical";
      annotations = {
        summary = "Host is not answering Prometheus";
        description = "node-exporter at {{ $labels.instance }} has been unreachable for 5 minutes: the host is down, off the tailnet, or node-exporter has stopped. Its checks will go stale too.";
      };
    }
    {
      # Same as HostDown, for hosts that reboot themselves after an update.
      alert = "HostDown";
      expr = ''up{host=~"${rebootHostRegex}"} == 0'';
      for = "20m";
      labels.severity = "critical";
      annotations = {
        summary = "Host is not answering Prometheus";
        description = "node-exporter at {{ $labels.instance }} has been unreachable for 20 minutes (longer than an auto-update reboot takes): the host is down, off the tailnet, or node-exporter has stopped. Its checks will go stale too.";
      };
    }
    {
      alert = "FilesystemAlmostFull";
      # ZFS is left to the sanoid-capacity check: a dataset's size is its
      # usage plus the pool's free space, so per-dataset percentages mislead.
      expr = ''
        (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|ramfs|squashfs|overlay|nsfs|zfs|fuse.*"}
          / node_filesystem_size_bytes) > 0.9
        and node_filesystem_readonly == 0
      '';
      for = "15m";
      labels.severity = "warning";
      annotations = {
        summary = "{{ $labels.mountpoint }} is over 90% full";
        description = "{{ $value | humanizePercentage }} used on {{ $labels.device }}.";
      };
    }
    {
      alert = "SystemdUnitFailed";
      # Checks never fail their unit; their result is reported by their own
      # rules instead. auto-update failures come from Cadence (its check per
      # host, and foreman's deploy-failure-triage), so they aren't reported
      # twice.
      expr = ''node_systemd_unit_state{state="failed",name!~"check-.*|auto-update\\.service"} == 1'';
      for = "15m";
      labels.severity = "warning";
      annotations = {
        summary = "{{ $labels.name }} has failed";
        description = "Logs: journalctl -u {{ $labels.name }} on {{ $labels.host }}";
      };
    }
    {
      alert = "ZfsPoolDegraded";
      expr = ''node_zfs_zpool_state{state!="online"} > 0'';
      for = "5m";
      labels.severity = "critical";
      annotations = {
        summary = "ZFS pool {{ $labels.zpool }} is {{ $labels.state }}";
        description = "Run zpool status -x on {{ $labels.host }}. A degraded pool has lost its redundancy.";
      };
    }
    {
      alert = "DriveTooHot";
      # Disks whose temperature reaches hwmon through the drivetemp module
      # (romeo loads it). Hard drives are rated to ~60 C; past 50 C for a
      # while means the case airflow isn't keeping up with them.
      expr = ''
        node_hwmon_temp_celsius{sensor="temp1"}
          * on(instance, chip) group_left(chip_name) node_hwmon_chip_names{chip_name="drivetemp"}
          > 50
      '';
      for = "15m";
      labels.severity = "warning";
      annotations = {
        summary = "A drive on {{ $labels.host }} is at {{ $value }} C";
        description = "hwmon chip {{ $labels.chip }} (drivetemp) has been above 50 C for 15 minutes. The part after the underscore is the disk's SCSI address (H:C:T:L); lsblk -S on the host shows which disk that is. Check the case fans and their curves (romeo: nixos/romeo/2.hardware-configuration.nix).";
      };
    }
    {
      alert = "CheckResultsUnreadable";
      expr = "node_textfile_scrape_error == 1";
      for = "15m";
      labels.severity = "warning";
      annotations = {
        summary = "node-exporter cannot read the custom check results";
        description = "A .prom file in /var/lib/node-exporter-textfile is malformed (usually extra metrics a check wrote to $CHECK_METRICS). The affected checks will also go stale. node-exporter logs the file and the error.";
      };
    }
  ];
in
{
  assertions = map
    (host: {
      assertion = builtins.elem host scrapedHosts;
      message = "${host} defines services.bcnelson.checks but whiskey does not scrape it; add it to nodeTargets in nixos/whiskey/services/monitoring.nix.";
    })
    (lib.attrNames checkRules);

  services.prometheus = {
    rules = [
      (builtins.toJSON {
        groups = [{ name = "core"; rules = coreRules; } { name = "downtime"; rules = downtimeRules; }]
          ++ lib.mapAttrsToList (host: rules: { name = "checks-${host}"; inherit rules; }) checkRules;
      })
    ];

    alertmanagers = [{
      static_configs = [{ targets = [ "127.0.0.1:${toString config.services.prometheus.alertmanager.port}" ]; }];
    }];

    alertmanager = {
      enable = true;
      listenAddress = "127.0.0.1";
      # Single instance: don't open the HA gossip port on every interface.
      extraFlags = [ "--cluster.listen-address=" ];
      configuration = {
        route = {
          receiver = "ntfy";
          # Every alert is its own group. alertmanager-ntfy sends one message
          # per alert in a webhook, and a group re-sends all of its alerts
          # whenever one joins, so a shared group (say, three datasets behind
          # on one host) would re-push the ones already firing.
          group_by = [ "..." ];
          group_wait = "30s";
          group_interval = "5m";
          repeat_interval = "12h";
          # Every alert goes to foreman (romeo), which has Claude investigate it
          # and files a Forgejo issue (alert-triage in
          # nixos/romeo/services/foreman/workflows), and then on to ntfy as
          # before. A child route that matches stops the parent's receiver, so
          # ntfy is the second child rather than the root's receiver. foreman
          # only needs a firing alert once, and resolved once: a weekly repeat
          # just adds a fresh look to the open issue.
          #
          # On ntfy, critical alerts repeat every 12h (the root's interval) and
          # warnings once a day: a warning that holds steady (a pool at 84%)
          # otherwise pushed twice a day for weeks.
          routes = [
            { receiver = "foreman"; continue = true; repeat_interval = "168h"; }
            { receiver = "ntfy"; matchers = [ ''severity="critical"'' ]; }
            { receiver = "ntfy"; repeat_interval = "24h"; }
          ];
        };
        # A host that is down takes its units, checks and replication with it;
        # report the HostDown, not everything that follows from it (to ntfy
        # and foreman alike).
        inhibit_rules = [{
          source_matchers = [ ''alertname="HostDown"'' ];
          target_matchers = [ ''alertname!="HostDown"'' ];
          equal = [ "host" ];
        }];
        receivers = [
          {
            name = "ntfy";
            webhook_configs = [{
              url = "http://127.0.0.1:${toString ntfyPort}/hook";
              send_resolved = true;
            }];
          }
          {
            name = "foreman";
            webhook_configs = [{
              url = "https://foreman.h.b.nel.family/hooks/alert-triage";
              send_resolved = true;
              # envsubst'd from environmentFile at start (the module's
              # ExecStartPre), so the token stays out of the store.
              http_config.authorization.credentials = "$FOREMAN_HOOK_TOKEN";
              # One alert per webhook (group_by above) is what alert-triage
              # expects.
              max_alerts = 1;
            }];
          }
        ];
      };
      environmentFile = config.age-template.files.alertmanager-foreman-env.path;
    };

    alertmanager-ntfy = {
      enable = true;
      settings = {
        # The module's default (8000) is healthchecks.
        http.addr = "127.0.0.1:${toString ntfyPort}";
        ntfy = {
          baseurl = "https://ntfy.sh";
          notification = {
            # A topic on ntfy.sh is effectively a password, so the real one
            # comes from the secret file below.
            topic = "";
            priority = ''status == "firing" ? (labels.severity == "critical" ? "urgent" : "high") : "default"'';
            templates.title = ''
              {{ if eq .Status "resolved" }}Resolved: {{ end }}{{ with .Labels.host }}[{{ . }}] {{ end }}{{ index .Annotations "summary" }}
            '';
          };
        };
      };
      extraConfigFiles = [ config.age-template.files.alertmanager-ntfy-topic.path ];
    };
  };

  # Shared with foreman on romeo (same rekeyFile, nixos/romeo/services/foreman.nix).
  age.secrets.foreman-hook-alertmanager = {
    rekeyFile = ../../../secrets/store/shared/foreman_hook_alertmanager.age;
    generator.script = "alnum";
  };
  age-template.files.alertmanager-foreman-env = {
    vars.token = config.age.secrets.foreman-hook-alertmanager.path;
    content = "FOREMAN_HOOK_TOKEN=$token";
  };

  age-template.files.alertmanager-ntfy-topic = {
    vars.topic = config.age.secrets.ntfy_topic.path;
    content = ''
      ntfy:
        notification:
          topic: "$topic"
    '';
  };
}
