# The family cluster: k3s where family members host their own apps, each
# tenant sandboxed from romeo and from each other (modules/nixos/familyCluster,
# docs/family-cluster.md). Tenants: ./tenants.nix (whiskey's Forgejo reads it
# too).
{
  config,
  lib,
  ...
}: let
  volumes = "${config.data.dirs.level4}/fam-volumes";
in {
  # kube-router (k3s's network policies) rewrites iptables' filter table
  # wholesale, which races a reload of the iptables NixOS firewall and can
  # leave romeo dropping everything, ssh included. The nftables firewall has
  # its own tables, so the two never touch.
  networking.nftables.enable = true;
  # Replace only the tables NixOS declares on a reload, not the whole
  # ruleset. With the default flush, every firewall change wiped podman's
  # `inet netavark` table (its port forwards) and the containers' published
  # ports stayed dead until `podman network reload --all`: on 2026-12-25 the
  # CrowdSec bouncer's new tables reloaded the firewall and audiobookshelf
  # (and every other podman service) answered 502 for ~10 minutes. The same
  # goes for the iptables-nft tables k3s/kube-router own.
  networking.nftables.flushRuleset = false;

  services.bcnelson.familyCluster = {
    enable = true;
    domain = "apps.nel.family";
    nodeIP = "192.168.3.7";
    tenants = lib.mapAttrs (_: t: {inherit (t) members;}) (import ./tenants.nix);
    nginx = {
      enable = true;
      acmeHost = "apps.nel.family";
    };
    # Apps' volumes (and the registry and build caches) on ZFS, snapshotted
    # and replicated with the rest of level4. Images and containerd stay on
    # the NVMe root under /var/lib/rancher.
    volumePath = volumes;
    famd = {
      ciIssuer = "https://git.bcnelson.dev/api/actions";
      oidcIssuer = "https://auth.nel.family/application/o/fam/";
    };
    runner = {
      enable = true;
      secretFile = config.age.secrets.forgejo-runner-family.path;
      uuidFile = ../../../../secrets/store/shared/forgejo_runner_family.pub;
    };
    # Registered on whiskey (services/forgejo.nix), like the one above.
    jobsRunner = {
      enable = true;
      secretFile = config.age.secrets.forgejo-runner-family-jobs.path;
      uuidFile = ../../../../secrets/store/shared/forgejo_runner_family_jobs.pub;
    };
  };

  age.secrets.forgejo-runner-family-jobs = {
    rekeyFile = ../../../../secrets/store/shared/forgejo_runner_family_jobs.age;
    generator.script = import ../../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  # A dataset of its own (created on first boot, see below), under level4's
  # snapshot and replication policy.
  systemd.services.fam-volumes-dataset = {
    description = "Create the family cluster's volume dataset";
    requires = ["zfs-mount.service"];
    after = ["zfs-mount.service"];
    before = ["k3s.service"];
    requiredBy = ["k3s.service"];
    path = [config.boot.zfs.package];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      zfs list vault/data/level4/fam-volumes >/dev/null 2>&1 \
        || zfs create -o mountpoint=${volumes} vault/data/level4/fam-volumes
      [ "$(zfs get -H -o value mounted vault/data/level4/fam-volumes)" = yes ] \
        || zfs mount vault/data/level4/fam-volumes
    '';
  };

  security.acme.certs."apps.nel.family" = {
    domain = "*.apps.nel.family";
    group = "nginx";
  };
}
