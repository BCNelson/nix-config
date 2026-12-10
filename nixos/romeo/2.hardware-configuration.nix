{ inputs, config, lib, modulesPath, pkgs, ... }:
let
  # Fan curves for the PRIME B550-PLUS, written into the board's NCT6798D
  # Super I/O at boot (romeo-fan-curves.service below).
  #
  # The curves stay in the chip's own Smart Fan IV mode (pwmN_enable = 5):
  # the hardware runs them, so nothing in Linux has to stay alive for the
  # fans to keep following the CPU. A hung or panicked kernel leaves them
  # working (and the watchdog / kernel.panic below reboot it, after which
  # the BIOS curves take over until the unit runs again). The unit only
  # replaces the BIOS-written curve points; if it fails, it forces every
  # header to full speed rather than leave a half-written curve behind.
  #
  # Temperature source: the BIOS uses temp8 "PECI Agent 0 Calibration",
  # which on this board reads a steady ~11 C below k10temp Tctl (measured
  # 10.8-13.4 C across Tctl 52-77 C, 2026-12-09). TSI0 (temp13) tracks Tctl
  # directly but the driver rejects it as a curve source (only temp1-10 are
  # selectable). So the curve is written in Tctl -- the number Grafana
  # shows -- and shifted by fanTctlOffset when it is programmed.
  fanTctlOffset = 11;
  fanTempSource = 8;

  # Smart Fan IV has five points and interpolates linearly between them
  # (verified 2026-12-09). The kernel docs call the last point the "critical
  # temperature" that forces full speed, but on this board it does nothing:
  # with point 4 at 165 and the source 11 C above point 5, the fans stayed at
  # 165 (point5_pwm is read-only 255). So full speed has to come from point 4
  # itself -- keep point 4 at 100% in every curve. Point 1 sits well below
  # idle so the fan never drops under it.

  # CPU cooler and the AIO_PUMP case fans: ramp early, the CPU's own cooling.
  cpuCurve = [
    { tctl = 30; percent = 30; }
    { tctl = 50; percent = 30; }
    { tctl = 65; percent = 65; }
    { tctl = 80; percent = 100; }
    { tctl = 85; percent = 100; } # "critical"; inert on this board, see above
  ];

  # CHA_FAN1/2 are Noctua NF-F12 iPPC-3000s: loud above ~1500 rpm, so they
  # stay near their floor until the CPU is properly hot. 25% is ~1000 rpm,
  # above the fan's 750 rpm minimum. All-core load tops out at Tctl 67-68
  # (power-limited), which lands at ~40%. The disks sat at 30-34 C with these
  # fans at ~1470 rpm (2026-12-09); drivetemp below puts their temperatures
  # in node-exporter to keep an eye on that.
  chassisCurve = [
    { tctl = 30; percent = 25; }
    { tctl = 55; percent = 25; }
    { tctl = 68; percent = 40; }
    { tctl = 85; percent = 100; }
    { tctl = 90; percent = 100; } # "critical"; inert on this board, see above
  ];

  # Headers (fan/pwm index on the chip). Labels follow the usual ASUS B550
  # layout; the "pump" header actually drives case fans, and the BIOS won't
  # offer a custom curve for it, but the chip accepts one (tested 2026-12-09).
  fanHeaders = {
    "1" = { label = "CHA_FAN1"; curve = chassisCurve; };
    "2" = { label = "CPU_FAN"; curve = cpuCurve; };
    "3" = { label = "CHA_FAN2"; curve = chassisCurve; };
    "6" = { label = "AIO_PUMP"; curve = cpuCurve; };
  };

  toPwm = percent: percent * 255 / 100;
  toMilli = tctl: (tctl - fanTctlOffset) * 1000;

  setFanHeader = n: h: ''
    echo "pwm${n} (${h.label})"
    put pwm${n}_enable 5
    put pwm${n}_temp_sel ${toString fanTempSource}
    ${lib.concatImapStrings (i: p: ''
      put pwm${n}_auto_point${toString i}_temp ${toString (toMilli p.tctl)}
      put pwm${n}_auto_point${toString i}_pwm ${toString (toPwm p.percent)}
    '') h.curve}
  '';

  fanCurveScript = pkgs.writeShellScript "romeo-fan-curves" ''
    set -euo pipefail

    hw=""
    for d in /sys/class/hwmon/hwmon*; do
      if [ "$(cat "$d/name")" = nct6798 ]; then hw=$d; fi
    done
    if [ -z "$hw" ]; then
      echo "nct6798 hwmon device not found; leaving the BIOS curves in place" >&2
      exit 1
    fi
    cd "$hw"

    failsafe() {
      echo "fan curve setup failed; forcing all headers to full speed" >&2
      for n in ${lib.concatStringsSep " " (lib.attrNames fanHeaders)}; do
        echo 0 > "pwm''${n}_enable" || true
      done
    }
    trap failsafe ERR

    # Write a value and read it back; a mismatch counts as a failure.
    put() {
      echo "$2" > "$1"
      got=$(cat "$1")
      if [ "$got" != "$2" ]; then
        echo "$1: wrote $2, reads back $got" >&2
        return 1
      fi
    }

    ${lib.concatStrings (lib.mapAttrsToList setFanHeader fanHeaders)}
    echo "fan curves applied"
  '';
in
{
  imports =
    [
      (modulesPath + "/installer/scan/not-detected.nix")
      inputs.nixos-hardware.nixosModules.common-cpu-amd
    ];

  boot.initrd.availableKernelModules = [ "xhci_pci" "ahci" "mpt3sas" "nvme" "usbhid" "usb_storage" "sd_mod" ];
  boot.initrd.kernelModules = [ "i915" "xe" ];  # Load both drivers, i915 first for A380
  # nct6775 drives the board's NCT6798D Super I/O, the only source of fan RPM,
  # PWM duty and SYSTIN; without it node-exporter sees no motherboard fans.
  # drivetemp exposes each SATA/SAS disk's temperature as hwmon, so
  # node-exporter reports it (the chassis fans follow the CPU, not the disks).
  boot.kernelModules = [ "kvm-amd" "nct6775" "drivetemp" ];
  boot.extraModulePackages = [ ];

  fileSystems."/" =
    {
      device = "/dev/disk/by-uuid/a8500844-3dc2-4ac0-b443-adf3d75b512c";
      fsType = "ext4";
    };

  fileSystems."/boot" =
    {
      device = "/dev/disk/by-uuid/6D58-A60D";
      fsType = "vfat";
    };

  boot = {
    kernelPackages = pkgs.linuxPackages_6_12;
    zfs = {
      extraPools = [ "vault" "trove" ];
      forceImportRoot = false;
      devNodes = "/dev/disk/by-partlabel";
    };
  };

  boot.kernelParams = [
    # A380 (i915) configuration
    "i915.enable_guc=3"
    "i915.force_probe=56a5"
    
    # AMD IOMMU fix for B580
    "iommu=pt"
    "pcie_aspm=off"
  ];

  services.zfs.autoScrub.enable = true;

  swapDevices = [ ];

  # No disk swap (ZFS root), but a small compressed swap in RAM gives the
  # kernel somewhere to push cold anon pages of idle services and lets
  # systemd-oomd use swap-aware pressure ("No swap; memory pressure usage
  # will be degraded" otherwise). 8G is the uncompressed ceiling, not a
  # reservation; zstd typically stores it in ~2-3G.
  zramSwap = {
    enable = true;
    memoryMax = 8 * 1024 * 1024 * 1024;
  };

  hardware.enableAllFirmware = true;
  hardware.enableRedistributableFirmware = true;
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver     # VA-API (iHD) for A380 transcoding
      vpl-gpu-rt             # QuickSync Video runtime
      intel-compute-runtime  # OpenCL + Level Zero for B580 AI
      level-zero             # Level Zero API
    ];
  };

  # Consistent GPU device ordering
  environment.sessionVariables = {
    LIBVA_DRIVER_NAME = "iHD";
    ZE_ENABLE_PCI_ID_DEVICE_ORDER = "1";
    ZE_FLAT_DEVICE_HIERARCHY = "FLAT";
  };

  # udev rules for stable GPU symlinks based on driver
  services.udev.extraRules = ''
    # Intel Arc A380 (i915) - Media GPU (Jellyfin, Frigate)
    SUBSYSTEM=="drm", KERNEL=="renderD*", DRIVERS=="i915", SYMLINK+="dri/by-driver/i915-render", MODE="0666"
    SUBSYSTEM=="drm", KERNEL=="card*", DRIVERS=="i915", SYMLINK+="dri/by-driver/i915-card", MODE="0666"

    # Intel Arc B580 (xe) - AI GPU (Ollama)
    SUBSYSTEM=="drm", KERNEL=="renderD*", DRIVERS=="xe", SYMLINK+="dri/by-driver/xe-render", MODE="0666"
    SUBSYSTEM=="drm", KERNEL=="card*", DRIVERS=="xe", SYMLINK+="dri/by-driver/xe-card", MODE="0666"
  '';

  # GPU diagnostic tools
  environment.systemPackages = with pkgs; [
    intel-gpu-tools     # intel_gpu_top
    vulkan-tools        # vulkaninfo
    nvtopPackages.full  # GPU monitoring (supports Intel)
  ];

  networking.useDHCP = lib.mkDefault true;
  networking.hostId = "aa99924f";

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.amd.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;

  systemd.services.romeo-fan-curves = {
    description = "Program romeo's fan curves into the NCT6798D";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = fanCurveScript;
    };
  };

  # The two LSI SAS9207-8i HBAs (SAS2308) run hot and sit in the airflow of
  # the chassis fans, which follow the CPU, not them. Their chip temperature
  # isn't in hwmon; the firmware reports it in MPI config page IO Unit 7
  # (offset 0x10: 16-bit temperature, then a units byte, 2 = Celsius), which
  # lsiutil can read. lsiutil numbers its ports by IOC, the same id the
  # kernel shows as the SCSI host's unique_id. Read-only: menu 9 (expert)
  # dumps the page and every following prompt gets the "quit" default.
  # Idle readings, 2026-12-09: 77/77 C with the chassis fans at ~1470 rpm,
  # 81/82 C at ~950 rpm (chassisCurve). CHA_FAN2 at full speed took
  # 08:00.0 down to 60 C but 0a:00.0 only to 79 C: that card sits outside
  # CHA_FAN2's airflow.
  services.bcnelson.checks.hba-temp = {
    description = "The SAS HBAs are reporting a sane temperature";
    runtimeInputs = [ pkgs.lsiutil ];
    interval = "1m";
    script = ''
      ports=$(echo 0 | lsiutil 2>&1 || true)
      {
        echo "# HELP hba_temperature_celsius IOC (chip) temperature of an LSI SAS HBA, from MPI IO Unit Page 7."
        echo "# TYPE hba_temperature_celsius gauge"
      } >> "$CHECK_METRICS"
      found=0
      for h in /sys/class/scsi_host/host*; do
        case "$(cat "$h/proc_name")" in mpt2sas|mpt3sas) ;; *) continue ;; esac
        ioc=$(cat "$h/unique_id")
        pci=$(basename "$(readlink -f "$h/device/..")")
        board=$(cat "$h/board_name")
        port=$(awk -v n="ioc$ioc" '$2 == n { sub(/\.$/, "", $1); print $1 }' <<<"$ports")
        if [ -z "$port" ]; then
          echo "$pci: lsiutil lists no port for ioc$ioc" >&2
          exit 1
        fi
        page=$(printf 'e\n9\n0\n7\n\n\n\n\n0\n0\n' | lsiutil -p "$port" 2>&1 || true)
        word=$(awk '$1 == "0010" { print $3; exit }' <<<"$page")
        if [ -z "$word" ]; then
          echo "$pci: no IO Unit Page 7 from lsiutil port $port" >&2
          exit 1
        fi
        v=$((16#$word))
        temp=$((v & 0xffff))
        units=$(((v >> 16) & 0xff))
        if [ "$units" -ne 2 ]; then
          echo "$pci: IOC temperature units $units, not Celsius" >&2
          exit 1
        fi
        echo "$pci ($board, lsiutil port $port): $temp C"
        echo "hba_temperature_celsius{pci=\"$pci\",board=\"$board\"} $temp" >> "$CHECK_METRICS"
        found=$((found + 1))
      done
      [ "$found" -gt 0 ]
    '';
    alert = {
      expr = ''max by (host, pci) (hba_temperature_celsius{host="${config.networking.hostName}"}) > 90'';
      for = "15m";
      summary = "SAS HBA {{ $labels.pci }} on {{ $labels.host }} is at {{ $value }} C";
      description = "The SAS2308 HBAs idle around 80 C; above 90 C for 15 minutes the case airflow over the PCIe slots isn't keeping up. CHA_FAN2 cools 0000:08:00.0 strongly but barely reaches 0000:0a:00.0 (fan curves are in romeo/2.hardware-configuration.nix). Check the fans and the slot area for blockage.";
    };
  };

  # Reboot instead of freezing: a panic used to hang romeo forever
  # (kernel.panic = 0), and a hard kernel hang now trips the chipset's SP5100
  # TCO watchdog. Either way the board resets and the BIOS fan curves take
  # over again during POST.
  boot.kernel.sysctl."kernel.panic" = 10;
  systemd.settings.Manager.RuntimeWatchdogSec = "30s";
}