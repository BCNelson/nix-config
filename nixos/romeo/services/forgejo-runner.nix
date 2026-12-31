{
  config,
  lib,
  pkgs,
  ...
}:
let
  image = "docker://ghcr.io/catthehacker/ubuntu:act-22.04";

  # The runner and every job container run under this user's rootless Podman,
  # so job containers are confined to its user namespace instead of being
  # root on romeo. A fixed uid keeps the user socket path stable.
  runnerUser = "forgejo-runner";
  runnerUid = 1010;
  userManager = "user@${toString runnerUid}.service";
  podmanSocket = "/run/user/${toString runnerUid}/podman/podman.sock";
  jobPodmanSocket = "/run/podman/podman.sock";

  # Rootless containers reach the host only through pasta's
  # host.containers.internal mapping: neither the job network's gateway nor
  # romeo's LAN IP answers from inside. Connections arrive as local traffic,
  # so wildcard-bound host ports are reachable without a firewall rule while
  # loopback-only services are not.
  hostFromJobs = "host.containers.internal";
  cacheProxyPort = 4101;

  # Jobs that build with Nix use romeo's nix-daemon instead of a Nix of their
  # own: the job opts in by mounting /nix read-only (container.volumes in the
  # workflow) and putting ciNixBin on its PATH. The client in the container
  # talks to the daemon over /nix/var/nix/daemon-socket (connecting to a
  # socket works on a read-only mount); builds run in romeo's sandbox as
  # nixbld and land in romeo's store, so they are shared and cached between
  # jobs. Job code itself stays in the rootless container, and the runner
  # user is not a trusted Nix user, so it cannot change substituters or
  # disable the sandbox. Opt-in, not in `options`: a global /nix mount would
  # cover the nixos/nix image's own /nix and break those jobs.
  #   container:
  #     image: ghcr.io/catthehacker/ubuntu:act-22.04
  #     volumes: ["/nix:/nix:ro"]
  #   env: { NIX_REMOTE: daemon }
  #   steps: - run: echo /nix/var/ci/bin >> "$GITHUB_PATH"
  # Builds run outside user-1010.slice, so the CI memory cap below doesn't
  # cover them.
  #
  # The client's max-jobs wins: the daemon applies it even for untrusted
  # clients, and a job container has no nix.conf, so CI got Nix's default of
  # 1 and built everything one derivation at a time while romeo's own
  # max-jobs = 32 never applied (oscar-os's three independent Gradle apps
  # back to back, 2026-12). The wrappers default the client to 4: enough for
  # a job's independent builds to overlap, while up to `capacity` jobs at
  # once times 4 builds stays sane for memory, since builds escape the CI
  # slice's cap. A workflow can still override it with NIX_CONFIG.
  ciNixDir = "/nix/var/ci";
  ciNixConf = pkgs.writeText "forgejo-ci-nix.conf" ''
    max-jobs = 4
  '';
  # Each tool is a symlink to the multi-call `nix`, which acts on argv[0];
  # makeWrapper's `exec -a "$0"` keeps that intact.
  ciNix = pkgs.runCommand "forgejo-ci-nix" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    mkdir -p $out/bin
    # The daily Silo updater uses jq even in the minimal job container.
    ln -s ${lib.getExe pkgs.jq} $out/bin/jq
    for f in ${config.nix.package}/bin/*; do
      makeWrapper "$f" "$out/bin/$(basename "$f")" \
        --set-default NIX_USER_CONF_FILES ${ciNixConf}
    done
  '';

  runnerSecretFile = ../../../secrets/store/shared/forgejo_runner_romeo.age;
  # Written by the generator (modules/nixos/forgejoProvision/runner-secret.nix).
  runnerUuidFile = ../../../secrets/store/shared/forgejo_runner_romeo.pub;
  homeFirstSecretFile = ../../../secrets/store/shared/forgejo_runner_romeo_home_first.age;
  homeFirstUuidFile = ../../../secrets/store/shared/forgejo_runner_romeo_home_first.pub;
in
{
  # The runner's secret is generated, and shared with whiskey (same rekeyFile in
  # nixos/whiskey/services/forgejo.nix), where forgejo-provision registers it
  # with Forgejo. No UI registration step: the secret is the runner's token,
  # and its UUID is derived from it and committed next to it as the .pub.
  age.secrets.forgejo-runner-romeo = {
    rekeyFile = runnerSecretFile;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  age.secrets.forgejo-runner-romeo-home-first = {
    rekeyFile = homeFirstSecretFile;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  # The family cluster's runner (label `family`, tenant CI only; see
  # docs/family-cluster.md). Declared ahead of the runner itself so its one
  # rekey can be batched; shared with whiskey like the secret above.
  age.secrets.forgejo-runner-family = {
    rekeyFile = ../../../secrets/store/shared/forgejo_runner_family.age;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  users.users.${runnerUser} = {
    # isNormalUser for the automatic subuid/subgid range rootless Podman needs.
    isNormalUser = true;
    uid = runnerUid;
    group = runnerUser;
    description = "Forgejo Actions runner (rootless Podman)";
    # Also holds the runner's state directory and Podman's image storage.
    home = "/var/lib/forgejo-runner";
    createHome = true;
    shell = "${pkgs.shadow}/bin/nologin";
    # Starts the user manager at boot, which brings up the podman.socket user
    # unit the Podman module enables for every user.
    linger = true;
  };
  users.groups.${runnerUser} = { };

  services.forgejo-runner.instances.romeo = {
    enable = true;

    # The module only knows rootful runtimes: it would add the runner to the
    # docker and podman groups, which is root-equivalent. Both are disabled
    # and the rootless socket is wired up below instead.
    runtimes = {
      docker = false;
      podman = false;
    };

    settings = {
      runner = {
        # Keep every job in a container; do not expose a host-execution label.
        labels = [
          "docker:${image}"
          "ubuntu-latest:${image}"
          "ubuntu-22.04:${image}"
        ];
        # One daemon can execute several jobs concurrently. Bounded by the
        # CI slice below, not by CPU: at 8, three herdr-android Gradle builds
        # (~2-6G each) plus a nix-config check-hosts (~6G) sat at MemoryHigh,
        # thrashing in reclaim for 25+ minutes while the queue grew (2026-11-30).
        capacity = 5;
        # Jobs get the runner's Podman socket (container.docker_host below),
        # so testcontainers works everywhere. It must connect through the
        # pasta mapping, and bind-mount the socket by its host path.
        envs = {
          TESTCONTAINERS_HOST_OVERRIDE = hostFromJobs;
          TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE = podmanSocket;
          # testcontainers-go only switches to Podman's default network when
          # DOCKER_HOST names a podman.sock; otherwise its reaper asks for
          # Docker's `bridge` network, which Podman rejects.
          DOCKER_HOST = "unix://${jobPodmanSocket}";
        };
      };
      # The internal cache server is only spoken to by the proxy and rejects
      # requests without the proxy's secret; pin it so it stops landing on a
      # random port.
      cache = {
        port = 4100;
        proxy_port = cacheProxyPort;
        actions_cache_url_override = "http://${hostFromJobs}:${toString cacheProxyPort}";
      };
      # Mount the socket the runner itself uses (DOCKER_HOST) into every job at
      # /var/run/docker.sock. It is the rootless user's own Podman, so a job can
      # reach other jobs' containers but nothing beyond that user.
      container = {
        docker_host = "automount";
        # The same socket again at a Podman-looking path, for DOCKER_HOST.
        #
        # --oom-score-adj: the rootless Podman service runs at oom_score_adj
        # 200 (user@.service + user-unit defaults). Podman 6 clamps a new
        # container's requested 0 up to 200 with a warning, but every Docker-
        # API exec (how act runs each step) asks for the container's 0 again,
        # and lowering it is EPERM: "crun: write to /proc/self/oom_score_adj:
        # Permission denied", every job dead at its first step (2026-11-20).
        # Raising is always allowed, and throwaway job containers should be
        # the kernel's first OOM victims on romeo anyway.
        options = "-v ${podmanSocket}:${jobPodmanSocket} --oom-score-adj=500";
        valid_volumes = [
          podmanSocket
          "/nix"
        ];
      };
      # One registration per repository owner (scoped in
      # nixos/whiskey/services/forgejo.nix), so other accounts' repos can't
      # run jobs here. They share `capacity`. The daemon exits if any of them
      # isn't registered yet: deploy a new one on whiskey first.
      server.connections = {
        # The `bcnelson` user's repos.
        forgejo = {
          url = "https://git.bcnelson.dev/";
          uuid = lib.removeSuffix "\n" (builtins.readFile runnerUuidFile);
        };
        home-first = {
          url = "https://git.bcnelson.dev/";
          uuid = lib.removeSuffix "\n" (builtins.readFile homeFirstUuidFile);
        };
      };
    };
    secrets.server.connections = {
      forgejo.token_url = config.age.secrets.forgejo-runner-romeo.path;
      home-first.token_url = config.age.secrets.forgejo-runner-romeo-home-first.path;
    };
  };

  # The stable path jobs put on PATH (see ciNix above). Part of the system
  # closure, so it survives garbage collection.
  systemd.tmpfiles.rules = [ "L+ ${ciNixDir} - - - - ${ciNix}" ];

  systemd.services.forgejo-runner-romeo = {
    requires = [ userManager ];
    after = [ userManager ];
    environment.DOCKER_HOST = "unix://${podmanSocket}";
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = runnerUser;
      Group = runnerUser;
      # Deliberately outside user-1010.slice (the CI budget below). Inside it,
      # the daemon was throttled along with its jobs whenever they hit
      # MemoryHigh: its UpdateTask/UpdateLog calls timed out, so it never
      # heard that jobs were cancelled and kept them running (2026-11-30).
      # Its own cap instead; it is mostly log buffers (peak ~2.7G).
      MemoryHigh = "3G";
      MemoryMax = "4G";
    };
  };

  # One memory budget for all CI jobs. Job containers live in the runner user's
  # rootless Podman, i.e. under user-1010.slice, not under the runner service,
  # and with capacity = 8 concurrent jobs that slice peaked at 42G (2026-11).
  # romeo has no disk swap, so an unbounded build could push the kernel OOM
  # killer onto immich, jellyfin or postgres. MemoryHigh throttles and reclaims
  # first; at MemoryMax the OOM kill stays inside this slice, where job
  # containers (--oom-score-adj=500 below) are the first victims.
  #
  # 28G/32G (was 20G/24G): at 20G a nix-config check-hosts (~15G) plus the
  # homefirst image jobs sat at MemoryHigh, 65M throttle events, with the
  # evaluators re-reading their own evicted pages at 2 GB/s for 3h (2026-12-27,
  # two checks at once; check.yml and update.yml now queue on one concurrency
  # group). romeo had 16G+ available and the ARC gave memory back the whole
  # time; this ceiling was the only thing short. MemoryMax keeps the OOM kill
  # inside this slice.
  # asDropin: user-1010.slice is instantiated from systemd's user-.slice
  # template; a full unit file would replace it rather than extend it.
  systemd.slices."user-${toString runnerUid}" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryHigh = "28G";
      MemoryMax = "32G";
    };
  };

  # Testcontainers' reaper (Ryuk) is commonly disabled under Podman, so
  # containers from cancelled or crashed jobs can outlive them. Remove
  # testcontainers leftovers older than the runner's default 3h job timeout,
  # plus stopped containers and dangling images.
  systemd.services.forgejo-runner-podman-gc = {
    description = "Prune leftover Forgejo job containers";
    requires = [ userManager ];
    after = [ userManager ];
    path = [
      pkgs.podman
      pkgs.coreutils
    ];
    environment.XDG_RUNTIME_DIR = "/run/user/${toString runnerUid}";
    serviceConfig = {
      Type = "oneshot";
      User = runnerUser;
      Group = runnerUser;
    };
    script = ''
      cutoff=$(( $(date +%s) - 4 * 3600 ))
      for id in $(podman ps -aq --filter label=org.testcontainers=true); do
        created=$(podman inspect --format '{{.Created.Unix}}' "$id" 2>/dev/null) || continue
        if [ "$created" -lt "$cutoff" ]; then
          podman rm -f "$id"
        fi
      done
      podman container prune -f --filter until=4h
      podman image prune -f
      podman volume prune -f --filter until=24h
    '';
  };
  systemd.timers.forgejo-runner-podman-gc = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "10m";
    };
  };

  # The recovery specialisation deliberately starts no containers. Remove the
  # runner there too.
  specialisation.recovery.configuration.services.forgejo-runner.instances = lib.mkForce { };
}
