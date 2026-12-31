# The family CI runners. `family` (this file's `runner`) deploys tenants'
# apps; `family-ubuntu` (`jobsRunner`, at the end) runs whatever else they
# want in CI: tests, builds, linting.
#
# The first: runs tenants' deploy jobs (label `family`).
#
# A tenant's job is their own code, so it gets what tenant apps get and
# less: rootless Podman as a user of its own (fam-runner, not romeo's
# forgejo-runner), a fixed Nix-built image (git, fam-deploy, CA bundle;
# nothing pulled from a registry), a memory cap, and an egress filter on
# that user: the internet, famd and DNS only. No LAN, no tailnet, none of
# romeo's other ports. All a job needs is Forgejo (to fetch the commit) and
# famd (to deploy); building happens in the tenant's BuildKit, not here.
#
# The runner is registered on whiskey (forgejo provision) with the shared
# secret, as a global runner: Forgejo can't scope one runner to several
# orgs. A non-tenant repository that targets `family` gets the same locked
# box and nothing else -- famd only deploys for tenants.
{
  config,
  lib,
  pkgs,
  ...
}: let
  fc = config.services.bcnelson.familyCluster;
  cfg = fc.runner;
  user = "fam-runner";
  inherit (cfg) uid;
  podmanSocket = "/run/user/${toString uid}/podman/podman.sock";
  userManager = "user@${toString uid}.service";
  stateDir = "/var/lib/fam-runner/runner";

  ciImage = pkgs.dockerTools.buildLayeredImage {
    name = "fam.local/ci";
    # Tagged by content: a new image is a new tag, so the load below
    # never mistakes an old image for the current one.
    tag = null;
    contents = with pkgs; [bashInteractive coreutils gitMinimal cacert fc.package busybox];
    extraCommands = "mkdir -p tmp && chmod 1777 tmp";
    config.Env = [
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      "GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      "PATH=/bin"
    ];
  };
  imageRef = "${ciImage.imageName}:${ciImage.imageTag}";

  # The general runner: a user of its own, so a job that breaks out of its
  # container still can't touch the deploy runner's token or image.
  jobs = fc.jobsRunner;
  jobsUser = "fam-jobs";
  jobsSocket = "/run/user/${toString jobs.uid}/podman/podman.sock";
  jobsUserManager = "user@${toString jobs.uid}.service";
  jobsHome = "/var/lib/fam-jobs";
  jobsDisk = "/var/lib/fam-jobs.img";

  # Egress for everything a runner's user runs (the daemon, and jobs'
  # traffic, which pasta sends from the user's own sockets). Local
  # destinations: DNS and `localPorts` only. Elsewhere: the internet.
  egress = uid: localPorts: {
    family = "inet";
    # Only packets whose socket belongs to the user enter `runner`. A
    # packet with no socket (a kernel-made RST, say) has no uid at all, so
    # `meta skuid != <uid> accept` would let it fall through to the drops
    # below -- that dropped romeo's own loopback traffic in the VM test.
    content = ''
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${toString uid} jump runner
      }
      chain runner {
        fib daddr type local tcp dport { ${lib.concatMapStringsSep ", " toString localPorts} } accept
        fib daddr type local meta l4proto { tcp, udp } th dport 53 accept
        fib daddr type local drop
        ip daddr { ${lib.concatStringsSep ", " fc.blockedNetworks} } drop
        ip6 daddr { fc00::/7, fe80::/10 } drop
        # The LAN's machines also have public IPv6 addresses, from a prefix
        # the ISP can change. What marks them is being on-link: the internet
        # is behind the router, whose address is link-local.
        meta nfproto ipv6 rt ip6 nexthop != fe80::/10 drop
      }
    '';
  };
in {
  options.services.bcnelson.familyCluster.runner = {
    enable = lib.mkEnableOption "the family CI runner (Forgejo Actions label `family`)";
    secretFile = lib.mkOption {
      type = lib.types.str;
      description = "The runner's secret (modules/nixos/forgejoProvision/runner-secret.nix).";
    };
    uuidFile = lib.mkOption {
      type = lib.types.path;
      description = "The .pub the generator writes next to the secret (the runner's UUID).";
    };
    forgejoURL = lib.mkOption {
      type = lib.types.str;
      default = "https://git.bcnelson.dev/";
    };
    uid = lib.mkOption {
      type = lib.types.int;
      default = 1011;
      description = "Fixed, so the rootless Podman socket path is stable.";
    };
    capacity = lib.mkOption {
      type = lib.types.int;
      default = 2;
    };
    memory = lib.mkOption {
      type = lib.types.str;
      default = "4G";
      description = "MemoryMax for every job together.";
    };
  };

  options.services.bcnelson.familyCluster.jobsRunner = {
    enable = lib.mkEnableOption "the general CI runner for tenants (Forgejo Actions label `family-ubuntu`)";
    secretFile = lib.mkOption {
      type = lib.types.str;
      description = "The runner's secret (modules/nixos/forgejoProvision/runner-secret.nix).";
    };
    uuidFile = lib.mkOption {
      type = lib.types.path;
      description = "The .pub the generator writes next to the secret (the runner's UUID).";
    };
    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/catthehacker/ubuntu:act-22.04";
      description = "What a job runs in unless its workflow names a `container`.";
    };
    uid = lib.mkOption {
      type = lib.types.int;
      default = 1012;
      description = "Fixed, so the rootless Podman socket path is stable.";
    };
    capacity = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Jobs at once, all tenants together.";
    };
    memory = lib.mkOption {
      type = lib.types.str;
      default = "6G";
      description = "MemoryMax for every job together.";
    };
    diskSize = lib.mkOption {
      type = lib.types.str;
      default = "40G";
      description = ''
        Size of the filesystem holding images, containers and caches (a
        sparse file). Jobs can fill this one, never the host's. Only used
        when the file is created.
      '';
    };
    cachePort = lib.mkOption {
      type = lib.types.port;
      default = 4110;
      description = "The actions/cache server; its proxy, which jobs talk to, is on the next port.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (fc.enable && cfg.enable) {
      users.users.${user} = {
        isNormalUser = true; # subuid/subgid ranges for rootless Podman
        inherit uid;
        group = user;
        description = "Family cluster CI runner (rootless Podman)";
        home = "/var/lib/fam-runner";
        createHome = true;
        shell = "${pkgs.shadow}/bin/nologin";
        linger = true;
      };
      users.groups.${user} = {};

      services.forgejo-runner.instances.family = {
        enable = true;
        runtimes = {
          docker = false;
          podman = false;
        };
        settings = {
          runner = {
            labels = ["family:docker://${imageRef}"];
            inherit (cfg) capacity;
            # Jobs reach famd directly (host.containers.internal is romeo,
            # via pasta) but ask for tokens minted for its public URL.
            envs = {
              FAMD_URL = "http://host.containers.internal:${toString fc.famd.port}";
              FAM_AUDIENCE = fc.famd.ciAudience;
            };
            timeout = "30m";
          };
          container = {
            docker_host = "-"; # no socket in jobs: they don't need one
            force_pull = false; # the image is loaded below, never pulled
            options = "--oom-score-adj=500";
            valid_volumes = [];
          };
          server.connections.forgejo = {
            url = cfg.forgejoURL;
            uuid = lib.removeSuffix "\n" (builtins.readFile cfg.uuidFile);
          };
        };
        secrets.server.connections.forgejo.token_url = cfg.secretFile;
      };

      systemd.services.forgejo-runner-family = {
        requires = [userManager];
        after = [userManager];
        environment = {
          DOCKER_HOST = "unix://${podmanSocket}";
          HOME = lib.mkForce stateDir;
        };
        path = [pkgs.podman];
        serviceConfig = {
          DynamicUser = lib.mkForce false;
          # The module puts every instance under /var/lib/forgejo-runner/,
          # which on romeo is the other runner's private home: fam-runner
          # can't even enter it. Its own home instead.
          StateDirectory = lib.mkForce "fam-runner/runner";
          WorkingDirectory = lib.mkForce stateDir;
          User = user;
          Group = user;
          # The image comes from the Nix store; load it into the user's
          # Podman before taking jobs (a no-op when it is already there).
          # Through the user's Podman service (as the daemon's jobs are), so
          # this unit needs none of rootless Podman's setup itself.
          ExecStartPre = "${pkgs.writeShellScript "fam-ci-image" ''
            export CONTAINER_HOST=unix://${podmanSocket}
            podman --remote image exists ${imageRef} || podman --remote load -q -i ${ciImage}
          ''}";
          MemoryMax = "1G";
        };
      };

      # Jobs run under the user's manager, i.e. user-<uid>.slice.
      systemd.slices."user-${toString uid}" = {
        overrideStrategy = "asDropin";
        sliceConfig = {
          MemoryHigh = cfg.memory;
          MemoryMax = cfg.memory;
          CPUWeight = 20;
        };
      };

      # famd's port, to deploy.
      networking.nftables.tables.fam-runner-egress = egress uid [fc.famd.port];
    })

    # The general runner. Same box as above (rootless Podman, no socket or host
    # paths in jobs, internet only), with three differences: jobs pull any
    # image, so everything they write lives on a filesystem of fixed size; they
    # can't reach famd, since deploying is the other runner's work; and they get
    # actions/cache. Separate capacity and memory, so a slow test run never
    # holds up a deploy.
    #
    # Global like the other one, and for the same reason. Hence also a label
    # nobody else uses: with `ubuntu-latest` it would take jobs meant for
    # romeo's main runner.
    (lib.mkIf (fc.enable && jobs.enable) {
      users.users.${jobsUser} = {
        isNormalUser = true; # subuid/subgid ranges for rootless Podman
        inherit (jobs) uid;
        group = jobsUser;
        description = "Family cluster general CI runner (rootless Podman)";
        home = jobsHome;
        createHome = true;
        shell = "${pkgs.shadow}/bin/nologin";
        linger = true;
      };
      users.groups.${jobsUser} = {};

      systemd.services.fam-jobs-disk = {
        description = "Fixed-size filesystem for the family CI jobs";
        before = [jobsUserManager];
        path = [pkgs.e2fsprogs pkgs.util-linux pkgs.coreutils];
        # Podman has it in use; a changed script waits for the next boot.
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if [ ! -e ${jobsDisk} ]; then
            rm -f ${jobsDisk}.new
            (umask 077; truncate -s ${jobs.diskSize} ${jobsDisk}.new)
            mkfs.ext4 -q ${jobsDisk}.new
            mv ${jobsDisk}.new ${jobsDisk}
          fi
          # discard: space freed inside goes back to the host's filesystem.
          mountpoint -q ${jobsHome} || mount -o loop,nodev,discard ${jobsDisk} ${jobsHome}
          chown ${jobsUser}:${jobsUser} ${jobsHome}
          chmod 700 ${jobsHome}
        '';
      };
      # Never let Podman start on the bare directory underneath.
      systemd.services."user@${toString jobs.uid}" = {
        overrideStrategy = "asDropin";
        requires = ["fam-jobs-disk.service"];
        after = ["fam-jobs-disk.service"];
      };

      # No dash in the name: the module escapes it in the unit's name
      # (family\x2djobs), and the overrides below would miss the unit.
      services.forgejo-runner.instances.famjobs = {
        enable = true;
        runtimes = {
          docker = false;
          podman = false;
        };
        settings = {
          runner = {
            labels = ["family-ubuntu:docker://${jobs.image}"];
            inherit (jobs) capacity;
            timeout = "1h";
          };
          cache = {
            port = jobs.cachePort;
            proxy_port = jobs.cachePort + 1;
            actions_cache_url_override = "http://host.containers.internal:${toString (jobs.cachePort + 1)}";
          };
          container = {
            docker_host = "-"; # no socket in jobs
            options = "--oom-score-adj=500";
            valid_volumes = [];
          };
          server.connections.forgejo = {
            url = cfg.forgejoURL;
            uuid = lib.removeSuffix "\n" (builtins.readFile jobs.uuidFile);
          };
        };
        secrets.server.connections.forgejo.token_url = jobs.secretFile;
      };

      systemd.services.forgejo-runner-famjobs = {
        requires = [jobsUserManager];
        after = [jobsUserManager];
        environment = {
          DOCKER_HOST = "unix://${jobsSocket}";
          HOME = lib.mkForce "${jobsHome}/runner";
        };
        serviceConfig = {
          DynamicUser = lib.mkForce false;
          StateDirectory = lib.mkForce "fam-jobs/runner";
          WorkingDirectory = lib.mkForce "${jobsHome}/runner";
          User = jobsUser;
          Group = jobsUser;
          MemoryMax = "1G";
        };
      };

      systemd.slices."user-${toString jobs.uid}" = {
        overrideStrategy = "asDropin";
        sliceConfig = {
          MemoryHigh = jobs.memory;
          MemoryMax = jobs.memory;
          CPUWeight = 20;
        };
      };

      networking.nftables.tables.fam-jobs-egress = egress jobs.uid [jobs.cachePort (jobs.cachePort + 1)];

      # Leftovers of cancelled jobs, and images once the disk gets full.
      systemd.services.fam-jobs-gc = {
        description = "Prune the family CI jobs' containers and images";
        requires = [jobsUserManager];
        after = [jobsUserManager];
        path = [pkgs.podman pkgs.coreutils];
        environment.XDG_RUNTIME_DIR = "/run/user/${toString jobs.uid}";
        serviceConfig = {
          Type = "oneshot";
          User = jobsUser;
          Group = jobsUser;
        };
        script = ''
          export CONTAINER_HOST=unix://${jobsSocket}
          podman --remote container prune -f --filter until=4h
          podman --remote volume prune -f --filter until=24h
          used=$(df --output=pcent ${jobsHome} | tail -n1 | tr -dc 0-9)
          if [ "$used" -ge 70 ]; then
            podman --remote image prune -af
          fi
        '';
      };
      systemd.timers.fam-jobs-gc = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "hourly";
          RandomizedDelaySec = "10m";
        };
      };
    })
  ];
}
