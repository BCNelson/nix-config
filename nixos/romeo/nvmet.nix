{ pkgs, ... }:

# NVMe over TCP target: exports the vault/sierra-tier zvol to sierra, where it
# is the cold tier of a bcachefs pool (nixos/sierra/storage.nix). Only file
# data that sierra decides is cold ever lands here; bcachefs keeps all of its
# metadata on sierra's SSD, so losing this target can stall reads of cold
# files but cannot damage that filesystem.
#
# The zvol is created by hand, once:
#
#   zfs create -s -V 4T -o volblocksize=64k -o compression=lz4 -o dedup=off -o logbias=throughput vault/sierra-tier
#
# - sparse (-s): 4T is only a ceiling, nothing is reserved up front;
# - lz4, not zstd: sierra's bcachefs already zstd-compresses before sending,
#   lz4 gives up quickly on that and still collapses zero-filled blocks;
# - dedup off: measured ~2% duplication, and bcachefs extents don't line up
#   with zvol blocks anyway;
# - logbias=throughput: bcachefs flushes before every journal commit; without
#   it each flush writes the data twice (ZIL, then pool) on the raidz HDDs.
#
# It must stay OUTSIDE vault/data and vault/remotebackups: sanoid snapshots
# those (backups.nix), and a snapshot would pin every block sierra frees with
# discard, so the zvol would only ever grow.
#
# NixOS has no nvmet module, so the target is written straight into configfs.
let
  subsysNqn = "nqn.2026-12.family.nel:sierra-tier";
  # Must match environment.etc."nvme/hostnqn" in nixos/sierra/storage.nix.
  sierraHostNqn = "nqn.2014-08.org.nvmexpress:uuid:16f6046c-8929-4e9c-bbbd-912591eeeee4";
  # Fixed so sierra sees a stable /dev/disk/by-id/nvme-uuid.<this>.
  nsUuid = "88146c10-da91-4697-adec-8fe874d79d43";
  zvol = "/dev/zvol/vault/sierra-tier";
  # LAN, not tailscale0: no WireGuard overhead or 1280-byte MTU on the path
  # that carries the bulk data. The firewall below admits only sierra.
  listenAddr = "192.168.3.7";
  port = 4420;
  sierraAddr = "192.168.3.246";

  cfs = "/sys/kernel/config/nvmet";

  up = pkgs.writeShellApplication {
    name = "nvmet-sierra-tier-up";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      s=${cfs}/subsystems/${subsysNqn}
      h=${cfs}/hosts/${sierraHostNqn}
      p=${cfs}/ports/1

      mkdir -p "$h"

      mkdir -p "$s"
      echo 0 > "$s/attr_allow_any_host"
      [ -e "$s/allowed_hosts/${sierraHostNqn}" ] || ln -s "$h" "$s/allowed_hosts/"

      mkdir -p "$s/namespaces/1"
      if [ "$(cat "$s/namespaces/1/enable")" != 1 ]; then
        echo ${zvol} > "$s/namespaces/1/device_path"
        echo ${nsUuid} > "$s/namespaces/1/device_uuid"
        echo 1 > "$s/namespaces/1/enable"
      fi

      mkdir -p "$p"
      if [ ! -e "$p/subsystems/${subsysNqn}" ]; then
        echo tcp > "$p/addr_trtype"
        echo ipv4 > "$p/addr_adrfam"
        echo ${listenAddr} > "$p/addr_traddr"
        echo ${toString port} > "$p/addr_trsvcid"
        ln -s "$s" "$p/subsystems/"
      fi
    '';
  };

  # Reverse order; configfs refuses to remove anything still linked or enabled.
  down = pkgs.writeShellApplication {
    name = "nvmet-sierra-tier-down";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      s=${cfs}/subsystems/${subsysNqn}
      p=${cfs}/ports/1
      rm -f "$p/subsystems/${subsysNqn}"
      rmdir "$p" 2>/dev/null || true
      if [ -d "$s/namespaces/1" ]; then
        echo 0 > "$s/namespaces/1/enable"
        rmdir "$s/namespaces/1"
      fi
      rm -f "$s/allowed_hosts/${sierraHostNqn}"
      rmdir "$s" 2>/dev/null || true
      rmdir "${cfs}/hosts/${sierraHostNqn}" 2>/dev/null || true
    '';
  };
in
{
  imports = [ ../_mixins/roles/tcp-tuning.nix ];

  boot.kernelModules = [ "nvmet" "nvmet-tcp" ];

  systemd.services.nvmet-sierra-tier = {
    description = "NVMe/TCP target for sierra's bcachefs cold tier";
    wantedBy = [ "multi-user.target" ];
    after = [ "zfs-import.target" "network-online.target" "sys-kernel-config.mount" ];
    wants = [ "network-online.target" ];
    requires = [ "sys-kernel-config.mount" ];
    # Skip quietly until the zvol exists (it is created by hand, see above).
    unitConfig.ConditionPathExists = zvol;
    # network-online.target does not guarantee listenAddr is configured: at
    # boot it can be reached while the LAN link is still down, and binding the
    # port then fails with EADDRNOTAVAIL. Keep retrying until the address
    # shows up; the up script is safe to re-run after a partial attempt.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 5;
      ExecStartPre = "${pkgs.kmod}/bin/modprobe -a nvmet nvmet-tcp";
      ExecStart = "${up}/bin/nvmet-sierra-tier-up";
      ExecStop = "${down}/bin/nvmet-sierra-tier-down";
    };
  };

  # romeo's firewall is nftables (the family cluster needs it; see
  # modules/nixos/familyCluster).
  networking.firewall.extraInputRules = ''
    ip saddr ${sierraAddr} tcp dport ${toString port} accept comment "nvmet: sierra"
  '';
}
