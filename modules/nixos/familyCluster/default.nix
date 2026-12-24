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
  manifests = import ./manifests.nix {inherit cfg lib pkgs traefikImage;};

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
          Authentik usernames in this tenant. Informational for now: access
          is granted to the group "tenant-<name>", which OIDC login will carry.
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
      description = "Storage class for FamilyApp volumes.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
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
      images = [config.services.k3s.package.airgap-images traefikImage] ++ cfg.images;
      extraFlags = [
        "--resolv-conf=${resolvConf}"
        "--write-kubeconfig-mode=0600"
        "--secrets-encryption"
        # Our own Pod Security labels are per namespace; nothing cluster-wide.
        "--kube-apiserver-arg=anonymous-auth=false"
      ];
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
      manifests = manifests.all;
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
      serviceConfig = {
        ExecStartPre = "+${pkgs.writeShellScript "fam-controller-credentials" ''
          set -eu
          export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
          dir=$RUNTIME_DIRECTORY
          # k3s applies the token Secret shortly after the API comes up, and
          # the token controller fills it in a moment later.
          for _ in $(seq 1 300); do
            token=$(k3s kubectl -n fam-system get secret fam-controller-token \
              -o jsonpath='{.data.token}' 2>/dev/null | base64 -d) || true
            [ -n "$token" ] && break
            sleep 1
          done
          [ -n "$token" ] || { echo "no fam-controller token after 300s" >&2; exit 1; }
          install -m 0444 /dev/null "$dir/token"
          printf %s "$token" > "$dir/token"
          install -m 0444 /var/lib/rancher/k3s/server/tls/server-ca.crt "$dir/ca.crt"
        ''}";
        ExecStart = lib.concatStringsSep " " [
          "${cfg.package}/bin/fam-controller"
          "--token-file=%t/fam-controller/token"
          "--ca-file=%t/fam-controller/ca.crt"
          "--domain=${cfg.domain}"
          "--ingress-addr=${cfg.ingressClusterIP}:80"
          "--storage-class=${cfg.storageClass}"
        ];
        DynamicUser = true;
        RuntimeDirectory = "fam-controller";
        RuntimeDirectoryMode = "0700";
        Restart = "always";
        RestartSec = 2;
        # Hardening: it only talks to the API server and Traefik.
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
    };

    # Pods reach the host through cni0, and a NEW connection from there would
    # otherwise be admitted by every port romeo opens to its LAN. Only the API
    # server and kubelet (both authenticated; CoreDNS, metrics-server and
    # Traefik need them) are allowed. NEW only, so replies to connections the
    # host opens into pods (probes, nginx -> Traefik) pass.
    #
    # This cannot live in nixos-fw: kube-router's KUBE-ROUTER-INPUT sits
    # first in filter/INPUT (it re-asserts that position), and ACCEPTs pod
    # traffic, so nixos-fw never sees a packet from cni0 -- the VM test caught
    # exactly that. mangle/PREROUTING runs before any filter chain and before
    # DNAT, so ClusterIP traffic (10.43.x, not yet a local address) is not
    # matched; only connections addressed to the host itself are. A chain of
    # our own, flushed and re-linked idempotently, survives firewall reloads
    # without stacking duplicates.
    networking.firewall.extraCommands = ''
      iptables -t mangle -N fam-pod-to-host 2>/dev/null || true
      iptables -t mangle -F fam-pod-to-host
      iptables -t mangle -A fam-pod-to-host -m conntrack ! --ctstate NEW -j RETURN
      iptables -t mangle -A fam-pod-to-host -p tcp -m multiport --dports 6443,10250 -j RETURN
      iptables -t mangle -A fam-pod-to-host -j DROP
      iptables -t mangle -C PREROUTING -i cni0 -m addrtype --dst-type LOCAL -j fam-pod-to-host 2>/dev/null \
        || iptables -t mangle -I PREROUTING -i cni0 -m addrtype --dst-type LOCAL -j fam-pod-to-host
    '';
    networking.firewall.extraStopCommands = ''
      iptables -t mangle -D PREROUTING -i cni0 -m addrtype --dst-type LOCAL -j fam-pod-to-host 2>/dev/null || true
      iptables -t mangle -F fam-pod-to-host 2>/dev/null || true
      iptables -t mangle -X fam-pod-to-host 2>/dev/null || true
    '';

    services.nginx = lib.mkIf cfg.nginx.enable {
      enable = true;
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
