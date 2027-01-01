{ pkgs, ... }:

# Tiered storage: a bcachefs pool at /home/storage made of the SATA SSD (all
# metadata, default home for data), later a partition of the root NVMe (fast
# tier for build output), and a zvol on romeo reached over NVMe/TCP (cold tier,
# file data only). The romeo side is nixos/romeo/nvmet.nix.
#
# Nothing goes to romeo unless a directory opts in with
# `bcachefs set-file-option --background_target=net`: cold/ does so up front,
# and build-cache-sweep demotes idle cargo workspaces one at a time
# (home-manager/bcnelson/_mixins/build-cache.nix).
let
  subsysNqn = "nqn.2026-12.family.nel:sierra-tier";
  # Fixed so romeo's allowlist (allowed_hosts) keeps matching across rebuilds.
  # Must match sierraHostNqn in nixos/romeo/nvmet.nix.
  hostId = "16f6046c-8929-4e9c-bbbd-912591eeeee4";
  hostNqn = "nqn.2014-08.org.nvmexpress:uuid:${hostId}";
  romeo = "192.168.3.7";

  # --ctrl-loss-tmo=-1: after the link or romeo drops (romeo reboots itself for
  # auto-update), keep reconnecting every 5 s forever and queue IO meanwhile,
  # instead of failing it. Reads of cold files pause, then carry on; bcachefs
  # never sees an error. `nvme disconnect -n <nqn>` is the escape hatch that
  # fails queued IO if romeo is gone for good.
  # --nr-io-queues=4: one TCP connection per queue, so one stream backing off
  # on MoCA packet loss doesn't stall everything.
  connect = pkgs.writeShellApplication {
    name = "nvme-connect-sierra-tier";
    runtimeInputs = [ pkgs.nvme-cli pkgs.gnugrep ];
    text = ''
      if nvme list-subsys 2>/dev/null | grep -q "${subsysNqn}"; then
        exit 0
      fi
      nvme connect -t tcp -a ${romeo} -s 4420 -n ${subsysNqn} \
        --hostnqn=${hostNqn} --hostid=${hostId} \
        --nr-io-queues=4 --ctrl-loss-tmo=-1 --reconnect-delay=5
    '';
  };
in
{
  imports = [ ../_mixins/roles/tcp-tuning.nix ];

  # Out-of-tree since 6.17: this builds bcachefs-tools' kernel module against
  # the zen kernel, so a kernel bump can break the build.
  boot = {
    supportedFilesystems = [ "bcachefs" ];
    kernelModules = [ "nvme-tcp" ];
  };

  environment = {
    systemPackages = [ pkgs.nvme-cli ];
    etc."nvme/hostnqn".text = "${hostNqn}\n";
    etc."nvme/hostid".text = "${hostId}\n";
  };

  # Two rules. The first is for the pool's SATA SSD, a DRAM-less BX500 that
  # stalls for 30 s and more when it is nearly full and gets a queue of large
  # writes. On 2026-12-30 two writes hit the kernel's 30 s command timeout; one
  # was a btree node, so bcachefs went emergency read-only. Nearly all the
  # commands that timed out were writes, mostly 4 MiB (the default cap), so send
  # smaller ones, and wait out a stall for 120 s before failing the IO.
  #
  # The second: cap the request size on romeo's namespace (both the multipath head
  # nvme1n1 and its path node nvme1c1n1; matched by wwid, which is the fixed
  # nsUuid). nvmet-tcp advertises no MDTS, so the host allows 32 MiB requests
  # and merges 1 MiB writes up to ~15 MiB; romeo's nvmet_tcp (6.12) rejects
  # those with "failed to map data" (sc 0xf, Data SGL Length Invalid, DNR) and
  # the write fails with EIO (fio baseline 2026-12-25). 1 MiB is far above
  # anything bcachefs issues (extents <=128k, btree nodes 256k).
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_MODEL}=="CT1000BX500SSD1", ATTR{queue/max_sectors_kb}="512", ATTR{device/timeout}="120"
    ACTION=="add|change", SUBSYSTEM=="block", ATTR{wwid}=="uuid.88146c10-da91-4697-adec-8fe874d79d43", ATTR{queue/max_sectors_kb}="1024"
  '';

  # Checksums are only verified on read; a monthly scrub finds rot in data
  # nothing has read (and on romeo's tier, which has a single replica).
  services.bcachefs.autoScrub = {
    enable = true;
    fileSystems = [ "/home/storage" ];
    interval = "monthly";
  };

  # Not wantedBy anything: the /home/storage mount (2.hardware-configuration.nix)
  # pulls it in with x-systemd.requires.
  systemd.services.nvme-connect-sierra-tier = {
    description = "Connect romeo's NVMe/TCP cold tier";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${connect}/bin/nvme-connect-sierra-tier";
      ExecStop = "${pkgs.nvme-cli}/bin/nvme disconnect -n ${subsysNqn}";
      # With ctrl-loss-tmo=-1 a dead romeo would otherwise hold shutdown.
      TimeoutStopSec = 30;
    };
  };
}
