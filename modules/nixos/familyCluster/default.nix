# Family cluster: a single-node k3s where family members host their own apps,
# sandboxed from the host and from each other.
#
# This module is the platform floor -- the parts that have to be true no
# matter what a tenant deploys:
#
#   * every tenant pod runs under gVisor (its own user-space kernel), so a
#     compromised app is not one syscall away from romeo's kernel;
#   * a tenant's network can reach the internet and its own namespace, never
#     the LAN, the tailnet, romeo's own ports or another tenant;
#   * a tenant cannot publish a hostname that is not theirs, a NodePort, an
#     ExternalName/externalIPs service, or anything Pod Security "baseline"
#     forbids;
#   * all pods together get a fixed slice of romeo's memory (kubelet
#     allocatable), and each tenant a quota inside it.
#
# Ingress: romeo's nginx terminates TLS for *.<domain> and proxies to Traefik,
# which runs as an ordinary pod behind a fixed ClusterIP. Traefik never binds a
# host port, and k3s's own Traefik and servicelb (which would grab 80/443 from
# nginx) are disabled.
#
# Deploying apps (the FamilyApp controller), OIDC login, builds and the MCP
# server are later layers; see docs/family-cluster.md.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.bcnelson.familyCluster;
  dataImage = import ./data-image.nix {inherit pkgs;};
  dataImageRef = "${dataImage.imageName}:${dataImage.imageTag}";
  manifests = import ./manifests.nix {inherit cfg lib pkgs traefikImage dataImageRef;};
  buildManifests = import ./build.nix {inherit cfg lib buildkitImage registryImage;};

  # BuildKit with runc, which it uses for RUN steps inside its (gVisor)
  # sandbox. Root inside the pod is root inside gVisor, not on romeo.
  buildkitImage = pkgs.dockerTools.buildLayeredImage {
    name = "fam.local/buildkit";
    tag = pkgs.buildkit.version;
    contents = [pkgs.buildkit pkgs.runc pkgs.cacert pkgs.busybox];
    extraCommands = "mkdir -p tmp run var/lib/buildkit etc/buildkit && chmod 1777 tmp";
    config = {
      Entrypoint = ["${pkgs.buildkit}/bin/buildkitd"];
      Env = ["SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" "PATH=/bin"];
    };
  };

  registryImage = pkgs.dockerTools.buildLayeredImage {
    name = "fam.local/registry";
    tag = pkgs.distribution.version;
    contents = [pkgs.distribution];
    extraCommands = "mkdir -p var/lib/registry";
    config.Entrypoint = ["${pkgs.distribution}/bin/registry"];
  };

  # Reads its service account token for a host-side fam service.
  saCredentials = account:
    pkgs.writeShellScript "${account}-credentials" ''
      set -eu
      export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
      dir=$RUNTIME_DIRECTORY
      # k3s applies the token Secret shortly after the API comes up, and
      # the token controller fills it in a moment later.
      for _ in $(seq 1 300); do
        token=$(k3s kubectl -n fam-system get secret ${account}-token \
          -o jsonpath='{.data.token}' 2>/dev/null | base64 -d) || true
        [ -n "$token" ] && break
        sleep 1
      done
      [ -n "$token" ] || { echo "no ${account} token after 300s" >&2; exit 1; }
      install -m 0444 /dev/null "$dir/token"
      printf %s "$token" > "$dir/token"
      install -m 0444 /var/lib/rancher/k3s/server/tls/server-ca.crt "$dir/ca.crt"
    '';

  hardening = {
    DynamicUser = true;
    RuntimeDirectoryMode = "0700";
    Restart = "always";
    RestartSec = 2;
    CapabilityBoundingSet = "";
    NoNewPrivileges = true;
    PrivateDevices = true;
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
    RestrictNamespaces = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = ["@system-service" "~@privileged"];
  };

  famdHost = "fam.${cfg.domain}";

  # Traefik from nixpkgs, as an image k3s imports at start-up: no registry,
  # no pull from the internet, and the version moves with nixpkgs.
  traefikImage = pkgs.dockerTools.buildLayeredImage {
    name = "fam.local/traefik";
    tag = pkgs.traefik.version;
    contents = [pkgs.traefik];
    config.Entrypoint = ["${pkgs.traefik}/bin/traefik"];
  };

  # CoreDNS forwards whatever the node's resolv.conf names. romeo's points at
  # its own unbound, which pods must not reach (romeo's ports are closed to
  # them, see the firewall below) and which would answer split-horizon LAN
  # addresses anyway. Pods resolve the public view instead.
  resolvConf = pkgs.writeText "fam-k3s-resolv.conf" (
    lib.concatMapStrings (ns: "nameserver ${ns}\n") cfg.dnsUpstreams
  );

  # runsc reads its flags from this file (containerd passes ConfigPath).
  # systemd-cgroup: k3s's kubelet uses the systemd cgroup driver, so the
  # cgroup paths it hands containerd are slice:prefix:name triples that runsc
  # only parses in this mode.
  runscConfig = pkgs.writeText "runsc.toml" ''
    [runsc_config]
      systemd-cgroup = "true"
  '';

  tenantType = lib.types.submodule ({name, ...}: {
    options = {
      members = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          Authentik usernames in this tenant (their Forgejo usernames are the
          same). famd's MCP server and the fam CLI let them see and restart
          the tenant's apps; deploying is the tenant's Forgejo organization's
          business, so whiskey's forgejo provision should list them as its
          members too.
        '';
      };
      quota = {
        cpu = lib.mkOption {
          type = lib.types.str;
          default = "4";
          description = "Sum of CPU limits across the tenant's pods.";
        };
        memory = lib.mkOption {
          type = lib.types.str;
          default = "8Gi";
          description = "Sum of memory limits across the tenant's pods.";
        };
        storage = lib.mkOption {
          type = lib.types.str;
          default = "100Gi";
          description = "Sum of persistent volume claim requests.";
        };
        pods = lib.mkOption {
          type = lib.types.int;
          default = 30;
          description = "Maximum number of pods.";
        };
      };
      extraHosts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        example = ["cwnel.com" "*.cwnel.com"];
        description = ''
          Hostnames the tenant may use besides <app>-${name}.<domain>. A
          "*.example.com" entry admits exactly one label in front of it.
          DNS, certificates and the nginx vhost for these are yours to add.
        '';
      };
    };
  });
in {
  imports = [./runner.nix];

  options.services.bcnelson.familyCluster = {
    enable = lib.mkEnableOption "the family k3s cluster";

    domain = lib.mkOption {
      type = lib.types.str;
      example = "apps.nel.family";
      description = "Apps are published as <app>-<tenant>.<domain>.";
    };

    nodeIP = lib.mkOption {
      type = lib.types.str;
      example = "192.168.3.7";
      description = ''
        The node's address. Pinned rather than auto-detected so k3s cannot
        pick a docker, tailscale or container bridge, and because Traefik's
        network policy names it to reach the API server.
      '';
    };

    ingressClusterIP = lib.mkOption {
      type = lib.types.str;
      default = "10.43.0.80";
      description = "Fixed ClusterIP of Traefik's Service, which nginx proxies to.";
    };

    dnsUpstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["1.1.1.1" "9.9.9.9"];
      description = "Resolvers CoreDNS forwards to.";
    };

    blockedNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "10.0.0.0/8" # includes the pod and service networks: other tenants
        "172.16.0.0/12" # docker bridges
        "192.168.0.0/16" # the LAN
        "100.64.0.0/10" # the tailnet
        "169.254.0.0/16" # link-local
      ];
      description = "Destinations tenant pods may never reach.";
    };

    reserved = {
      memory = lib.mkOption {
        type = lib.types.str;
        default = "64Gi";
        description = ''
          Memory held back for everything on the host that is not a pod.
          The kubelet caps all pods together at total minus this
          (enforceNodeAllocatable), which is what keeps a tenant's OOM inside
          the cluster: romeo has no swap.
        '';
      };
      cpu = lib.mkOption {
        type = lib.types.str;
        default = "4";
        description = "CPU held back for the host when scheduling.";
      };
    };

    nginx = {
      enable = lib.mkEnableOption "an nginx vhost for *.<domain> proxying to Traefik";
      acmeHost = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Certificate (security.acme.certs.<name>) to serve; null serves plain HTTP.";
      };
    };

    volumePath = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/mnt/vault/data/level4/fam-volumes";
      description = ''
        Where volumes (apps' volumes, the registry, build caches) live on the
        host; null is k3s's /var/lib/rancher/k3s/storage. If it is a mount,
        order k3s.service after it.
      '';
    };
    cliPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../../pkgs/fam/cli-dist.nix {fam = cfg.package;};
      defaultText = lib.literalExpression "pkgs/fam/cli-dist.nix";
      description = "fam CLI builds for family members' computers, served at https://fam.<domain>/download/.";
    };
    tenants = lib.mkOption {
      type = lib.types.attrsOf tenantType;
      default = {};
      description = "Family members (or groups) with their own namespace, t-<name>.";
    };

    images = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [];
      description = "Extra images to import into k3s (tests, platform components).";
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.fam;
      defaultText = lib.literalExpression "pkgs.fam";
      description = "Package providing fam-controller.";
    };

    storageClass = lib.mkOption {
      type = lib.types.str;
      default = "local-path";
      description = "Storage class for FamilyApp volumes, builder caches and the registry.";
    };

    registryClusterIP = lib.mkOption {
      type = lib.types.str;
      default = "10.43.0.81";
      description = "Fixed ClusterIP of the platform registry.";
    };

    registrySize = lib.mkOption {
      type = lib.types.str;
      default = "50Gi";
      description = "Size of the platform registry's volume.";
    };

    builder = {
      cpu = lib.mkOption {
        type = lib.types.str;
        default = "4";
        description = "CPU limit of each tenant's builder.";
      };
      memory = lib.mkOption {
        type = lib.types.str;
        default = "4Gi";
        description = "Memory limit of each tenant's builder.";
      };
      cacheSize = lib.mkOption {
        type = lib.types.str;
        default = "30Gi";
        description = "Size of each tenant's build cache volume.";
      };
      keepStorage = lib.mkOption {
        type = lib.types.str;
        default = "20GB";
        description = "BuildKit garbage-collects its cache down to this.";
      };
      extraConfig = lib.mkOption {
        type = lib.types.lines;
        default = "";
        description = "Appended to every builder's buildkitd.toml (registry mirrors, ...).";
      };
    };

    famd = {
      ciIssuer = lib.mkOption {
        type = lib.types.str;
        default = "https://git.bcnelson.dev/api/actions";
        description = "Forgejo Actions OIDC issuer whose tokens may deploy.";
      };
      ciAudience = lib.mkOption {
        type = lib.types.str;
        default = "https://${famdHost}";
        defaultText = lib.literalExpression ''"https://fam.''${domain}"'';
        description = "Audience CI tokens must be minted for (famd's public URL).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8490;
        description = "famd's port (nginx proxies fam.<domain> to it; the family runner's jobs use it directly). Not opened in the firewall.";
      };
      authzPort = lib.mkOption {
        type = lib.types.port;
        default = 8492;
        description = "famd's sign-in gateway on nodeIP, which Traefik asks about every request.";
      };
      oidcIssuer = lib.mkOption {
        type = lib.types.str;
        default = "https://auth.nel.family/application/o/fam/";
        description = "Authentik issuer of the fam application (a public OIDC client with PKCE).";
      };
      forgejoURL = lib.mkOption {
        type = lib.types.str;
        default = "https://git.bcnelson.dev";
        description = ''
          Forgejo, where tenants' repositories live. famd mints short-lived
          JWTs for it (audience = this URL), which each member's Authorized
          Integration accepts: the fam CLI's git credentials.
        '';
      };
      loginGroup = lib.mkOption {
        type = lib.types.str;
        default = "fam-users";
        description = "Authentik group a person must be in to sign in to family apps at all.";
      };
      secureCookies = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Mark sign-in cookies Secure. Only plain-HTTP tests turn this off.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.nginx.acmeHost == null || cfg.nginx.enable;
        message = "services.bcnelson.familyCluster.nginx.acmeHost is set but nginx.enable is not: nothing would serve *.${cfg.domain} or famd.";
      }
      {
        # kube-router (k3s's network policy) rewrites iptables by saving the
        # whole filter table and restoring it. With the iptables firewall,
        # a restore that overlaps a firewall start or reload writes back a
        # half-built nixos-fw, or makes firewall-start fail mid-way: the VM
        # test saw nixos-fw reduced to its final refuse rule, dropping ssh
        # and loopback until the next firewall restart. iptables-nft has no
        # lock both sides honour. The nftables firewall keeps its rules in a
        # table kube-router never writes.
        #
        # Needed even with the firewall off: the pod-to-host block and the
        # runner's egress filter are nftables tables, which NixOS only loads
        # with nftables on.
        assertion = config.networking.nftables.enable;
        message = "familyCluster needs networking.nftables.enable = true: its own filters are nftables tables, and k3s's kube-router clobbers the iptables-based NixOS firewall when the two update at once.";
      }
      {
        assertion = lib.all (n: builtins.match "[a-z][a-z0-9]*" n != null) (lib.attrNames cfg.tenants);
        message = "familyCluster tenant names must be lowercase alphanumeric: they become namespace and hostname labels.";
      }
    ];

    services.k3s = {
      enable = true;
      role = "server";
      inherit (cfg) nodeIP;
      # traefik/servicelb would bind 80/443 on the host, which nginx owns.
      disable = ["traefik" "servicelb"];
      images = [config.services.k3s.package.airgap-images traefikImage buildkitImage registryImage dataImage] ++ cfg.images;
      extraFlags = [
        "--resolv-conf=${resolvConf}"
        "--write-kubeconfig-mode=0600"
        "--secrets-encryption"
        # Our own Pod Security labels are per namespace; nothing cluster-wide.
        "--kube-apiserver-arg=anonymous-auth=false"
      ]
      ++ lib.optional (cfg.volumePath != null) "--default-local-storage-path=${cfg.volumePath}";
      extraKubeletConfig = {
        systemReserved = {inherit (cfg.reserved) memory cpu;};
        enforceNodeAllocatable = ["pods"];
      };
      # k3s's base config plus a "runsc" runtime; the RuntimeClass "gvisor"
      # (manifests.nix) selects it.
      containerdConfigTemplateV3 = ''
        {{ template "base" . }}

        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc]
          runtime_type = "io.containerd.runsc.v1"
        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc.options]
          TypeUrl = "io.containerd.runsc.v1.options"
          ConfigPath = "${runscConfig}"
      '';
      manifests = manifests.all // buildManifests;
    };

    # containerd (a child of k3s) finds containerd-shim-runsc-v1 and runsc on
    # its PATH.
    systemd.services.k3s.path = [pkgs.gvisor];

    environment.systemPackages = [pkgs.kubectl];

    # The FamilyApp controller, on the host rather than in the cluster: its
    # live check goes to Traefik's ClusterIP exactly as nginx does, and it
    # needs no image. It acts as the fam-controller service account (crd.nix),
    # not as cluster admin; root only fetches that account's token for it.
    systemd.services.fam-controller = {
      description = "FamilyApp controller";
      after = ["k3s.service"];
      requires = ["k3s.service"];
      wantedBy = ["multi-user.target"];
      path = [config.services.k3s.package];
      serviceConfig =
        hardening
        // {
          ExecStartPre = "+${saCredentials "fam-controller"}";
          ExecStart = lib.concatStringsSep " " [
            "${cfg.package}/bin/fam-controller"
            "--token-file=%t/fam-controller/token"
            "--ca-file=%t/fam-controller/ca.crt"
            "--domain=${cfg.domain}"
            "--ingress-addr=${cfg.ingressClusterIP}:80"
            "--storage-class=${cfg.storageClass}"
          ];
          RuntimeDirectory = "fam-controller";
        };
    };

    # famd: CI deploys (and, next, the MCP server). Same shape as the
    # controller: on the host, as its own service account (build.nix), whose
    # one real power is impersonating fam-ci in a tenant's deploy group.
    systemd.services.famd = {
      description = "Family cluster front door (CI deploys)";
      after = ["k3s.service"];
      requires = ["k3s.service"];
      wantedBy = ["multi-user.target"];
      path = [config.services.k3s.package];
      serviceConfig =
        hardening
        // {
          ExecStartPre = "+${saCredentials "famd"}";
          ExecStart = lib.concatStringsSep " " ([
            "${cfg.package}/bin/famd"
            # All addresses, for the family runner's jobs (they reach romeo
            # through pasta, never via loopback). Not opened in the firewall
            # and closed to pods: from outside it is only nginx's fam.<domain>.
            "--listen=0.0.0.0:${toString cfg.famd.port}"
            "--token-file=%t/famd/token"
            "--ca-file=%t/famd/ca.crt"
            "--ci-issuer=${cfg.famd.ciIssuer}"
            "--ci-audience=${cfg.famd.ciAudience}"
            "--tenants=${lib.concatStringsSep "," (lib.attrNames cfg.tenants)}"
            "--registry=${cfg.registryClusterIP}:5000"
            "--work-dir=/var/lib/famd/work"
            "--fam-deploy=${cfg.package}/bin/fam-deploy"
            "--cli-dir=${cfg.cliPackage}"
            "--domain=${cfg.domain}"
            "--oidc-issuer=${cfg.famd.oidcIssuer}"
            "--login-group=${cfg.famd.loginGroup}"
            "--authz-listen=${cfg.nodeIP}:${toString cfg.famd.authzPort}"
            "--key-file=/var/lib/famd/signing-key.pem"
            "--forgejo-url=${cfg.famd.forgejoURL}"
            "--forgejo-audience=${cfg.famd.forgejoURL}"
            "--data-image=${dataImageRef}"
            "'--tenant-members=${lib.concatStringsSep ";" (lib.mapAttrsToList (n: t: "${n}=${lib.concatStringsSep "," t.members}") cfg.tenants)}'"
          ]
          ++ lib.optional (!cfg.famd.secureCookies) "--insecure-cookies");
          RuntimeDirectory = "famd";
          StateDirectory = "famd";
          # Holds famd's signing key (signing-key.pem) and work/, where
          # uploaded repositories are unpacked for one deploy each.
          StateDirectoryMode = "0700";
        };
    };

    # Pods pull famd's images through containerd on the host, which reaches
    # the registry's ClusterIP like any host process.
    environment.etc."rancher/k3s/registries.yaml".text = builtins.toJSON {
      mirrors."registry.fam.internal".endpoint = ["http://${cfg.registryClusterIP}:5000"];
    };

    # Pods reach the host through cni0, and a NEW connection from there would
    # otherwise be admitted by every port the host opens to its LAN. Only the
    # API server and kubelet (both authenticated; CoreDNS, metrics-server and
    # Traefik need them) are allowed. NEW only, so replies to connections the
    # host opens into pods (probes, nginx -> Traefik) pass.
    #
    # A table of our own at prerouting/mangle priority: before DNAT, so
    # ClusterIP traffic (10.43.x, not yet a local address) is not matched,
    # only connections addressed to the host itself. NixOS replaces it
    # atomically on reload and touches no other table.
    networking.nftables.tables.fam-pod-to-host = {
      family = "inet";
      content = ''
        chain prerouting {
          type filter hook prerouting priority mangle; policy accept;
          iifname "cni0" fib daddr type local ct state new tcp dport { 6443, 10250, ${toString cfg.famd.authzPort} } accept
          iifname "cni0" fib daddr type local ct state new drop
        }
      '';
    };
    # ...and nixos-fw (its own nftables table, so it sees pod traffic even
    # though kube-router's iptables rules accept it) must let those two in.
    # The gateway port is for Traefik; other pods reaching it learn nothing
    # (it only ever describes a session cookie the caller already holds).
    networking.firewall.interfaces.cni0.allowedTCPPorts = [6443 10250 cfg.famd.authzPort];

    services.nginx = lib.mkIf cfg.nginx.enable {
      enable = true;
      # famd: an exact name, so it wins over the wildcard below.
      virtualHosts.${famdHost} =
        {
          extraConfig = ''
            client_max_body_size 512m;
          '';
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString cfg.famd.port}";
            extraConfig = ''
              # Deploy progress streams back line by line.
              proxy_buffering off;
              proxy_request_buffering off;
              proxy_read_timeout 900s;
              proxy_send_timeout 900s;
            '';
          };
        }
        // lib.optionalAttrs (cfg.nginx.acmeHost != null) {
          useACMEHost = cfg.nginx.acmeHost;
          forceSSL = true;
        };
      virtualHosts."*.${cfg.domain}" =
        {
          extraConfig = ''
            client_max_body_size 0;
          '';
          locations."/" = {
            proxyPass = "http://${cfg.ingressClusterIP}:80";
            proxyWebsockets = true;
          };
        }
        // lib.optionalAttrs (cfg.nginx.acmeHost != null) {
          useACMEHost = cfg.nginx.acmeHost;
          forceSSL = true;
        };
    };
  };
}
