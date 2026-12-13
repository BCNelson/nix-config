{ config, pkgs, lib, inputs, ... }: {
  imports =
    [
      ../_mixins/roles/desktop
      ../_mixins/roles/gaming.nix
      ../_mixins/roles/docker.nix
      ../_mixins/roles/tailscale.nix
      ../_mixins/roles/flatpak.nix
      ../_mixins/roles/fonts.nix
      ../_mixins/roles/appimage.nix
      # Dev builds of tango's Chromium.
      ../_mixins/chromium-ccache-builder.nix
      ../_mixins/roles/nixified-ai.nix
      ../_mixins/roles/emulator.nix
      ../_mixins/hardware/streamdeck.nix
      ../_mixins/hardware/qmk.nix
      ../_mixins/hardware/platfromio.nix
      ../_mixins/hardware/logitech.nix
      ../_mixins/roles/nfs.nix
      ../_mixins/roles/workstation.nix
      ../_mixins/roles/forgejo-agent-token.nix
      ../_mixins/roles/actual-mcp-api-key.nix
      ../_mixins/roles/almanac-token.nix
      ./ollama.nix
      ./goose-desktop.nix
      ./herdr-web-ui.nix
      ./remote-desktop.nix
      ./gamestream.nix
      ./storage.nix
    ];
  networking.firewall = {
    enable = true;
    allowedTCPPortRanges = [
      { from = 1714; to = 1764; } # KDE Connect
      { from = 9090; to = 9100; } # local services
    ];
    allowedUDPPortRanges = [
      { from = 1714; to = 1764; } # KDE Connect
    ];
    allowedTCPPorts = [ 22000 ]; # Syncthing
    allowedUDPPorts = [ 22000 21027 ]; # Syncthing
  };
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];
  services.printing.enable = true;
  services.printing.drivers = [ pkgs.hplipWithPlugin ];

  fileSystems."/mnt/photos" = {
    device = "romeo.b.nel.family:/export/photos";
    fsType = "nfs";
    options = [ "noauto" "x-systemd.automount" "x-systemd.idle-timeout=600" "noatime" "x-systemd.requires=tailscaled.service" ];
  };

  environment.systemPackages = [
    pkgs.moonlight-qt # Moonlight client for streaming games from romeo (see nixos/romeo/gamestream.nix)
    pkgs.opendeck # Stream Deck controller (native; replaces the Flatpak, which rendered tofu)
    pkgs.qemu
    # Multiboot USB creator. System-wide rather than in home-manager because
    # every useful invocation (`sudo ventoy -i /dev/sdX`, `sudo ventoy-web`)
    # runs as root, which does not see the user profile's PATH.
    pkgs.ventoy-full
    (pkgs.writeShellScriptBin "qemu-system-x86_64-uefi" ''
      ${pkgs.qemu}/bin/qemu-system-x86_64 \
        -bios ${pkgs.OVMF.fd}/FV/OVMF.fd \
        "$@"
    '')
  ];

  # voxtype (see home-manager/bcnelson/_mixins/programs/voxtype.nix) types its
  # transcript with dotool, which needs /dev/uinput. The device currently also
  # picks up a uaccess ACL from the logitech and steam udev rules, but this
  # makes dictation independent of those.
  hardware.uinput.enable = true;
  users.users.bcnelson.extraGroups = [ "uinput" ];

  users.groups = {
    photos = {
      name = "photos";
      gid = 27000;
      members = [ "bcnelson" ];
    };
  };

  nix.settings.substituters = lib.mkBefore [ "https://nixcache.nel.family/" ];

  # The defaults (max-jobs = auto, cores = 0) mean 20 jobs that may each use
  # all 20 threads. CPU stays saturated either way; what that buys is peak
  # memory, which is what actually freezes a desktop.
  nix.settings = {
    max-jobs = 6;
    cores = 8;
  };

  age.secrets.ntfy_refresh_topic.rekeyFile = ../../secrets/store/ntfy_autoUpdate_topic.age;
  age.secrets.cadence_check_auto_update_sierra.rekeyFile =
    ../../secrets/store/cadence/checks/auto-update-sierra.age;

  services.bcnelson.autoUpdate = {
    enable = true;
    path = "/home/bcnelson/nix-config";
    reboot = false;
    refreshInterval = "6h";
    ntfy-refresh = {
      enable = true;
      topicFile = config.age.secrets.ntfy_refresh_topic.path;
    };
    healthCheck = {
      enable = true;
      url = "https://health.b.nel.family";
      uuidFile = config.age.secrets.cadence_check_auto_update_sierra.path;
    };
    user = "bcnelson";
  };

  # ventoy-full ships vendor binary blobs, so nixpkgs marks it insecure
  # (https://github.com/NixOS/nixpkgs/issues/404663). A predicate is used
  # instead of permittedInsecurePackages = [ "ventoy-<version>" ] so a routine
  # nixpkgs bump does not break this host's auto-update rebuild by hand-editing
  # a version string.
  nixpkgs.config.allowInsecurePredicate = pkg: lib.getName pkg == "ventoy";

  zramSwap.enable = true;

  # Phone access for oscar-os's oscar-rebuild CLI. systemd's own
  # 70-uaccess.rules already covers adb and fastboot (it matches the adb/
  # fastboot interface classes), but not a Pixel with debugging off: in
  # normal mode (when the CLI asks it to switch) and in accessory mode
  # (18d1:2d00/2d01) it exposes only generic vendor interfaces. Fastboot
  # (4ee0) is deliberately left out. The package ships those rules as
  # lib/udev/rules.d/70-oscar-os.rules.
  #
  # services.udev.packages, not extraRules: those land in 99-local.rules,
  # after 73-seat-late.rules has already acted on the uaccess tag, so a
  # TAG+="uaccess" there grants nothing on hotplug. The file has to sort
  # before 73.
  services.udev.packages = [inputs.oscar-os.packages.x86_64-linux.oscar-rebuild];

  # Root NVMe I/O control: blk-iocost, with mq-deadline underneath.
  #
  # The zen kernel defaults NVMe to kyber, which ignores cgroup io.weight, so
  # the IOWeight tiers in roles/desktop/responsiveness.nix and lowprio.nix did
  # nothing (Baloo once wrote ~200GB in an hour). BFQ fixed the weighting but
  # not the feel: it splits a fixed budget between queues and keeps the
  # device's own queue full. This Samsung 980 thermally throttles (~95C) under
  # sustained writes and drops to ~40MB/s; at that point every desktop read sits
  # behind lowprio.slice writeback already queued inside the drive (2026-11-20:
  # load 25, flush kworkers in D state, compositor stalls).
  #
  # iocost is latency-driven instead. When p95 completion latency misses the
  # targets below, it lowers vrate (the rate it issues at relative to the cost
  # model), keeping the device queue short, and hands what's left out by
  # io.weight, so session.slice (1000) and app.slice (100) get served first and
  # lowprio.slice / nix-daemon (10) absorb the slowdown. Writeback and swap are
  # charged to the cgroup that dirtied the pages, and an over-budget cgroup is
  # throttled in its own syscalls ("debt") rather than in the flusher threads.
  # The kernel picks a default cost model for the device; only the QoS is set.
  #
  #   rpct/rlat  95% of reads must complete within 5ms
  #   wpct/wlat  95% of writes within 10ms
  #   min/max    vrate floor/ceiling as % of the model; the floor is low so a
  #              throttling drive can still be paced down to its real speed
  #
  # Tune with the cost.vrate / cost.wait / cost.indebt fields of the `io.stat`
  # files in /sys/fs/cgroup. mq-deadline rather than none because it prefers reads
  # over writes and honours the idle ioprio class (kde-baloo). iocost does the
  # cgroup weighting, so BFQ would only add a second, conflicting one.
  #
  # DEVTYPE=="disk": io.cost.qos takes the whole disk, and the KERNEL glob
  # also matches partitions (nvme0n1p2).
  #
  # ID_PATH=="pci-*": local PCIe drives only. romeo's NVMe/TCP namespace
  # (storage.nix) is also an nvmeXnY disk, and these 5/10 ms targets on a
  # network+HDD device would pace it down to nothing.
  services.udev.extraRules = ''
    ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ENV{DEVTYPE}=="disk", ENV{ID_PATH}=="pci-*", ATTR{queue/scheduler}="mq-deadline", RUN+="${pkgs.runtimeShell} -c 'echo %M:%m enable=1 ctrl=user rpct=95 rlat=5000 wpct=95 wlat=10000 min=1 max=150 > /sys/fs/cgroup/io.cost.qos'"

    # WCH CH55x/CH32 ISP bootloader (wchisp). bcnelson isn't in plugdev here;
    # TAG+="uaccess" is what grants the logged-in seat user access.
    SUBSYSTEM=="usb", ATTRS{idVendor}=="4348", ATTRS{idProduct}=="55e0", MODE="0660", GROUP="plugdev", TAG+="uaccess"
    SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="55e0", MODE="0660", GROUP="plugdev", TAG+="uaccess"
  '';
}
