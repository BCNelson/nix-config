# The family CI runner: runs tenants' Forgejo Actions jobs (label `family`).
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

  config = lib.mkIf (fc.enable && cfg.enable) {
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

    # Egress for everything fam-runner runs (the daemon, and jobs' traffic,
    # which pasta sends from the user's own sockets). Local destinations:
    # famd's port and DNS only. Elsewhere: the internet, not private ranges.
    networking.nftables.tables.fam-runner-egress = {
      family = "inet";
      # Only packets whose socket belongs to fam-runner enter `runner`. A
      # packet with no socket (a kernel-made RST, say) has no uid at all, so
      # `meta skuid != <uid> accept` would let it fall through to the drops
      # below -- that dropped romeo's own loopback traffic in the VM test.
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} jump runner
        }
        chain runner {
          fib daddr type local tcp dport ${toString fc.famd.port} accept
          fib daddr type local meta l4proto { tcp, udp } th dport 53 accept
          fib daddr type local drop
          ip daddr { ${lib.concatStringsSep ", " fc.blockedNetworks} } drop
          ip6 daddr { fc00::/7, fe80::/10 } drop
        }
      '';
    };
  };
}
