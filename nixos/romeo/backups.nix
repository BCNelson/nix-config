{ config, lib, pkgs, libx, ... }:
let
  cadencePreHook = slug: ''
    ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
      "https://health.b.nel.family/ping/$(cat /run/agenix/cadence_check_${builtins.replaceStrings [ "-" ] [ "_" ] slug})/start" \
      || true
  '';
  cadencePostHook = slug: ''
    url="https://health.b.nel.family/ping/$(cat /run/agenix/cadence_check_${builtins.replaceStrings [ "-" ] [ "_" ] slug})"
    if [ "$exitStatus" -ne 0 ]; then url="$url/fail"; fi
    ${pkgs.systemd}/bin/journalctl _SYSTEMD_INVOCATION_ID="$INVOCATION_ID" \
        --no-pager --no-hostname -o short-iso 2>/dev/null \
      | tail -n 200 | tail -c 9000 \
      | ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
          -H "Content-Type: text/plain; charset=utf-8" \
          --data-binary @- \
          "$url" || true
  '';
  # Non-fatal: a successful backup must not fail the unit because the health
  # endpoint was unreachable. The missing ping itself trips the cadence check.
  cadencePingExec = slug: pkgs.writeShellScript "cadence-ping-${slug}" ''
    ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
      "https://health.b.nel.family/ping/$(cat /run/agenix/cadence_check_${builtins.replaceStrings [ "-" ] [ "_" ] slug})" \
      || true
  '';
  cadenceStartExec = slug: pkgs.writeShellScript "cadence-start-${slug}" ''
    exec ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
      "https://health.b.nel.family/ping/$(cat /run/agenix/cadence_check_${builtins.replaceStrings [ "-" ] [ "_" ] slug})/start"
  '';
  cadenceZfsScrubReport = slug: pkgs.writeShellScript "cadence-zfs-scrub-${slug}" ''
    set -u
    uuid="$(cat /run/agenix/cadence_check_${builtins.replaceStrings [ "-" ] [ "_" ] slug})"
    base="https://health.b.nel.family/ping/$uuid"
    result="''${SERVICE_RESULT:-unknown}"
    exit_code="''${EXIT_STATUS:-?}"
    status_output="$(${pkgs.zfs}/bin/zpool status 2>&1 || true)"
    errors_output="$(${pkgs.zfs}/bin/zpool status -x 2>&1 || true)"
    if [ "$result" = "success" ] && printf '%s\n' "$errors_output" | grep -q "all pools are healthy"; then
      url="$base"
    else
      url="$base/fail"
    fi
    body="SERVICE_RESULT=$result EXIT_STATUS=$exit_code

    zpool status -x:
    $errors_output

    zpool status:
    $status_output
    "
    ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
      --data-binary "$body" "$url" || true
  '';
  basicBorgJob = { repo, paths, cadenceSlug, prune ? null, exclude ? [ ] }: {
    inherit repo paths exclude;
    encryption.mode = "none";
    environment.BORG_RSH = "ssh -o 'StrictHostKeyChecking=no' -i ${config.age.secrets.borgbaseSshKey.path}";
    environment.BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK = "yes";
    extraCreateArgs = "--verbose --stats --checkpoint-interval 600";
    compression = "zstd,1";
    startAt = "*-*-* 0/6:00:00";
    prune = lib.mkIf (prune != null) prune;
    preHook = cadencePreHook cadenceSlug;
    postHook = cadencePostHook cadenceSlug;
  };
  # level3-5 otherwise live only on vault (raidz1); trove (raidz2) is a second
  # pool, so losing vault no longer loses them. (level1-3 also go offsite via
  # borg, level1-2 to vor.)
  troveCopies = {
    level3 = "trove/vaultLevel3";
    level4 = "trove/vaultLevel4";
    level5 = "trove/vaultLevel5";
  };
  # syncoid units that copy romeo's own snapshots; sanoid starts these.
  afterSnapshot = [
    "syncoid-vor-vault-Backups-level1"
    "syncoid-vor-vault-Backups-level2"
  ] ++ map (level: "syncoid-trove-${level}") (lib.attrNames troveCopies);
  borgReposSecrets =libx.getSecretWithDefault ./sensitive.nix "borgRepos" {
    level1 = "";
    level2 = "";
    level3 = "";
    level4 = "";
    level5 = "";
  };
in
{
  services.sanoid = {
    enable = true;
    datasets = {
      "vault/data/level1" = {
        hourly = 72;
        daily = 31;
        weekly = 52;
        monthly = 24;
        yearly = 10;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "vault/data/level2" = {
        hourly = 72;
        daily = 31;
        weekly = 52;
        monthly = 24;
        yearly = 10;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "vault/data/level3" = {
        hourly = 72;
        daily = 31;
        weekly = 24;
        monthly = 12;
        yearly = 2;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "vault/data/level4" = {
        hourly = 72;
        daily = 31;
        weekly = 24;
        monthly = 12;
        yearly = 2;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "vault/data/level5" = {
        hourly = 72;
        daily = 31;
        weekly = 24;
        monthly = 12;
        yearly = 2;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "trove/replaceable" = {
        hourly = 24;
        daily = 31;
        weekly = 8;
        monthly = 6;
        yearly = 1;
        useTemplate = [ "common" ];
        recursive = true;
      };
      "vault/remotebackups/VorNelsonData" = {
        hourly = 72;
        daily = 31;
        weekly = 26;
        monthly = 12;
        yearly = 5;
        useTemplate = [ "common" ];
        recursive = true;
        autosnap = false;
      };
      # Replication targets below: syncoid never prunes the receiving side.
      "vault/remotebackups/VorLevel2" = {
        hourly = 72;
        daily = 31;
        weekly = 52;
        monthly = 24;
        yearly = 10;
        useTemplate = [ "common" ];
        recursive = true;
        autosnap = false;
      };
    } // lib.genAttrs (lib.attrValues troveCopies) (_: {
      hourly = 72;
      daily = 31;
      weekly = 24;
      monthly = 12;
      yearly = 2;
      useTemplate = [ "common" ];
        recursive = true;
      autosnap = false;
    });
    templates = {
      # No `recursive` here: the NixOS module writes recursive=false into
      # every dataset section (its default), which overrides a template's, so
      # children went unsnapshotted (liveData/level2/postgresql on vor,
      # vault/data/level2/postgresql and level4/bwnelson on romeo). Each
      # dataset sets it instead.
      "common" = {
        autoprune = true;
        autosnap = true;
      };
    };
  };
  services.syncoid = {
    enable = true;
    commonArgs = [ "--debug" ];
    #https://github.com/NixOS/nixpkgs/pull/265543
    service.serviceConfig.PrivateUsers = lib.mkForce false;
    commands = {
      "vor/vault/Backups/NelsonData" = {
        source = "syncoid@vor.ck.nel.family:vault/Backups/NelsonData";
        target = "vault/remotebackups/VorNelsonData";
        # vault/Backups/NelsonData is itself a replication target: vor's local
        # syncoid receives into it hourly with `zfs receive -F`, which rolls back
        # (destroys) any snapshot newer than its base -- including a sync snap we
        # just made there, so every other pull failed with "dataset does not
        # exist". Don't write to it at all: pull the newest existing autosnap,
        # and skip vor's own syncoid_* snaps, which nothing on romeo prunes.
        extraArgs = [
          "--no-sync-snap"
          "--exclude-snaps=^syncoid_"
          "--compress=zstd-slow"
          "--source-bwlimit=15m"
          "--debug"
          "--sshoption=StrictHostKeyChecking=off"
        ];
        service.serviceConfig.ExecStartPost = "+${cadencePingExec "syncoid-romeo-NelsonData"}";
      };
      "vor/vault/Backups/level1" = {
        source = "vault/data/level1";
        target = "syncoid@vor.ck.nel.family:vault/Backups/bcnelson/level1";
        extraArgs = [
          "--compress=zstd-slow"
          "--source-bwlimit=15m"
          "--debug"
          "--sshoption=StrictHostKeyChecking=off"
        ];
        service.serviceConfig.ExecStartPost = "+${cadencePingExec "syncoid-romeo-level1"}";
      };
      "vor/vault/Backups/level2" = {
        source = "vault/data/level2";
        target = "syncoid@vor.ck.nel.family:vault/Backups/bcnelson/level2";
        # Recursive for vault/data/level2/postgresql (romeo's cluster;
        # postgresql.nix). sanoid snapshots children (recursive on vault/data/level2).
        recursive = true;
        extraArgs = [
          "--compress=zstd-slow"
          "--source-bwlimit=15m"
          "--debug"
          "--sshoption=StrictHostKeyChecking=off"
        ];
        service.serviceConfig.ExecStartPost = "+${cadencePingExec "syncoid-romeo-level2"}";
      };
      # Immich photos (and the nightly DB dumps Immich writes alongside them).
      # Pulled, like NelsonData, so vor never holds credentials for romeo; and
      # --no-sync-snap so romeo only needs send on vor (it replicates vor's
      # sanoid hourlies). Photos don't compress, so skip zstd-slow's CPU cost.
      "vor/liveData/level2" = {
        source = "syncoid@vor.ck.nel.family:liveData/level2";
        target = "vault/remotebackups/VorLevel2";
        # Recursive for liveData/level2/postgresql (vor's immich cluster;
        # vor/postgresql.nix). vor's sanoid snapshots children, and its
        # `zfs allow ... liveData/level2` covers descendants.
        recursive = true;
        # -u: the syncoid user can't mount, and the first full receive would
        # otherwise fail trying to.
        recvOptions = "u";
        extraArgs = [
          "--no-sync-snap"
          "--exclude-snaps=^syncoid_"
          "--compress=zstd-fast"
          "--source-bwlimit=15m"
          "--debug"
          "--sshoption=StrictHostKeyChecking=off"
        ];
        service.serviceConfig.ExecStartPost = "+${cadencePingExec "syncoid-romeo-VorLevel2"}";
      };
    } // lib.mapAttrs'
      (level: target: lib.nameValuePair "trove/${level}" {
        source = "vault/data/${level}";
        inherit target;
        recursive = true;
        recvOptions = "u";
        # syncoid prunes its previous sync snapshot on the target too, and the
        # module's default target permissions leave out destroy: every run
        # failed that prune ("zfs destroy ... failed: 256") and syncoid_*
        # snapshots piled up on trove. (The next run clears the backlog.)
        localTargetAllow = config.services.syncoid.localTargetAllow ++ [ "destroy" ];
        service.serviceConfig.ExecStartPost = "+${cadencePingExec "syncoid-romeo-trove-${level}"}";
      })
      troveCopies;
  };

  # The syncoid module has one global interval (hourly, i.e. :00), which races
  # sanoid's own :00 run: syncoid's sync snapshot lands a few seconds before
  # the hourly autosnap, so every transfer carried the *previous* hour's
  # autosnap and the targets sat 1-2h behind (past sanoid's 1h30m hourly_warn
  # for half of every hour).
  #
  # Jobs that copy romeo's own snapshots (the pushes to vor and the trove
  # copies) have no timer: sanoid starts them, ordered after it, so they run
  # the moment the hourly snapshot exists (also when sanoid fails, so a broken
  # prune doesn't stop replication).
  #
  # The pulls copy vor's snapshots, which romeo's sanoid can't see being
  # taken, so they keep a timer 5 minutes after vor's :00 sanoid run (vor's
  # liveData -> vault sync follows that run the same way, so NelsonData is
  # there by then too).
  systemd.services.sanoid = {
    # nixpkgs leaves it Type=simple, which counts as started (releasing
    # Before= units) when the process spawns, mid-snapshot. oneshot holds
    # them until sanoid exits, and has no start timeout to cut a long prune.
    serviceConfig.Type = "oneshot";
    wants = map (u: "${u}.service") afterSnapshot;
    before = map (u: "${u}.service") afterSnapshot;
  };
  # The pulls are Persistent, so after a reboot they fire at startup, possibly
  # before romeo's own unbound answers: ssh to vor and the cadence ping then
  # failed with "Could not resolve host" and left the unit failed (alerting)
  # until the next :05. Order them after the local resolver.
  systemd.services."syncoid-vor-liveData-level2" = {
    after = [ "unbound.service" "network-online.target" ];
    wants = [ "network-online.target" ];
  };
  systemd.services."syncoid-vor-vault-Backups-NelsonData" = {
    after = [ "unbound.service" "network-online.target" ];
    wants = [ "network-online.target" ];
  };
  systemd.timers = lib.genAttrs afterSnapshot (_: { enable = false; }) // {
    "syncoid-vor-liveData-level2".timerConfig.OnCalendar = lib.mkForce "*-*-* *:05:00";
    "syncoid-vor-vault-Backups-NelsonData".timerConfig.OnCalendar = lib.mkForce "*-*-* *:05:00";
  };

  age.secrets.borgbaseSshKey.rekeyFile = ../../secrets/store/romeo/borgbase_ssh_key.age;

  age.secrets.cadence_check_borgbackup_romeo_level1.rekeyFile =
    ../../secrets/store/cadence/checks/borgbackup-romeo-level1.age;
  age.secrets.cadence_check_borgbackup_romeo_level2.rekeyFile =
    ../../secrets/store/cadence/checks/borgbackup-romeo-level2.age;
  age.secrets.cadence_check_borgbackup_romeo_level3.rekeyFile =
    ../../secrets/store/cadence/checks/borgbackup-romeo-level3.age;
  age.secrets.cadence_check_syncoid_romeo_NelsonData.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-NelsonData.age;
  age.secrets.cadence_check_syncoid_romeo_level1.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-level1.age;
  age.secrets.cadence_check_syncoid_romeo_level2.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-level2.age;
  age.secrets.cadence_check_syncoid_romeo_VorLevel2.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-VorLevel2.age;
  age.secrets.cadence_check_syncoid_romeo_trove_level3.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-trove-level3.age;
  age.secrets.cadence_check_syncoid_romeo_trove_level4.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-trove-level4.age;
  age.secrets.cadence_check_syncoid_romeo_trove_level5.rekeyFile =
    ../../secrets/store/cadence/checks/syncoid-romeo-trove-level5.age;
  age.secrets.cadence_check_zfs_scrub_romeo.rekeyFile =
    ../../secrets/store/cadence/checks/zfs-scrub-romeo.age;

  systemd.services.zfs-scrub.serviceConfig = {
    ExecStartPre = "+${cadenceStartExec "zfs-scrub-romeo"}";
    ExecStopPost = "+${cadenceZfsScrubReport "zfs-scrub-romeo"}";
  };

  services.borgbackup.jobs = {
    level1 = basicBorgJob {
      repo = borgReposSecrets.level1;
      paths = "/mnt/vault/data/level1";
      cadenceSlug = "borgbackup-romeo-level1";
      prune.keep = {
        within = "7d";
        daily = 31;
        weekly = -1;
      };
    };
    level2 = basicBorgJob {
      repo = borgReposSecrets.level2;
      paths = "/mnt/vault/data/level2";
      cadenceSlug = "borgbackup-romeo-level2";
      # Mealie writes its log continuously; borg's "file changed while we
      # backed it up" is a warning (exit 1), which systemd counts as a failed
      # unit and SystemdUnitFailed alerted on. The archive was fine.
      # Immich's live Postgres files trip the same warning, and a file-by-file
      # copy of a running cluster isn't a usable database anyway: borg keeps
      # the dumps Immich writes to immich/photos/backups. (ZFS snapshots and
      # syncoid still cover the cluster itself.)
      exclude = [
        "/mnt/vault/data/level2/mealie/mealie.log"
        "/mnt/vault/data/level2/immich/database"
      ];
      prune.keep = {
        within = "7d";
        daily = 7;
        weekly = 4;
        monthly = 12;
        yearly = 5;
      };
    };
    level3 = basicBorgJob {
      repo = borgReposSecrets.level3;
      paths = "/mnt/vault/data/level3";
      cadenceSlug = "borgbackup-romeo-level3";
      # Chromium in prismcast rewrites its BrowserMetrics *.pma files live;
      # borg's "file changed while we backed it up" is a warning (exit 1)
      # that systemd counts as a failed unit. Pure telemetry, safe to skip.
      # Into the Fray's live SQLite db and WAL could be read at different
      # moments (a torn pair); its hourly fray-backup.db copy is what borg
      # keeps (services.fray.backup, ./services/fray.nix).
      exclude = [
        "/mnt/vault/data/level3/prismcast/chromedata/BrowserMetrics"
        "/mnt/vault/data/level3/fray/fray.db"
        "/mnt/vault/data/level3/fray/fray.db-wal"
        "/mnt/vault/data/level3/fray/fray.db-shm"
      ];
      prune.keep = {
        within = "7d";
        daily = 7;
        weekly = 4;
        monthly = 6;
      };
    };
    # level4 = basicBorgJob {
    #   repo = borgReposSecrets.level4;
    #   paths = "/mnt/vault/data/level4";
    # };
    # level5 = basicBorgJob {
    #   repo = borgReposSecrets.level5;
    #   paths = "/mnt/vault/data/level5";
    # };
  };
}
