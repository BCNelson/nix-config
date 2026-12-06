# H96 MAX M9 (Rockchip RK3576) Android TV box, on a mainline kernel.
#
# Board support follows gregordinary/boot2deb, which carries this board on mainline
# Linux and U-Boot; see ./sources.nix for the pins and docs/h96-max-m9.md for what
# was verified on our unit (tango) and how it is flashed.
#
# The kernel, its out-of-tree Wi-Fi module and U-Boot are cross-compiled from
# x86_64. Everything else in the closure is ordinary aarch64-linux, substituted
# from cache.nixos.org (anything left over builds under sierra's binfmt). That
# means this host's closure has to be built on an x86_64 machine: the box itself
# can't build its own kernel, and with 4 GB RAM / 32 GB eMMC it shouldn't.
{ config, lib, pkgs, ... }:
let
  sources = pkgs.callPackage ./sources.nix { };

  # x86_64 -> aarch64. A second nixpkgs instance, used only for these three.
  cross = import pkgs.path {
    localSystem = "x86_64-linux";
    crossSystem = pkgs.stdenv.hostPlatform.system;
  };

  # Imported, not callPackage'd: linuxPackagesFor re-overrides the kernel (with
  # `features` etc.), so its .override has to be the kernel's own, not one
  # callPackage would wrap around kernel.nix.
  kernel = import ./kernel.nix {
    inherit (cross) lib linux_7_3 buildPackages;
    inherit sources;
  };
  kernelPackages = (cross.linuxPackagesFor kernel).extend (kfinal: _: {
    aic8800 = kfinal.callPackage ./aic8800.nix { inherit sources; };
  });
  uboot = cross.callPackage ./uboot.nix { inherit sources; };

  # The AIC8800D80's Bluetooth is a UART HCI on ttyS4, not the driver's SDIO-BT
  # path. Raise BT_REG_ON (gpio1 PC7) and HOST_WAKE_BT (gpio1 PD4), then attach.
  # From boot2deb's devices/h96-max-m9/overlay/usr/lib/aic8800/bt-attach. gpiochip1
  # is stable because rk3576-fixes' patch 111 gives the GPIO banks aliases.
  btAttach = pkgs.writeShellScript "aic8800-bt-attach" ''
    set -e
    ${pkgs.libgpiod}/bin/gpioset --daemonize -c gpiochip1 23=1 28=1
    sleep 0.5
    exec ${pkgs.bluez}/bin/hciattach -n -s 1500000 /dev/ttyS4 any 1500000 flow nosleep
  '';
in
{
  imports = [ ./image.nix ];

  nixpkgs.hostPlatform = "aarch64-linux";

  # Chromium with its V4L2 AV1 decoder compiled in (nixpkgs' aarch64 build
  # leaves it out), cross-compiled against the native libraries: see
  # ./chromium-hybrid.nix. An overlay, so every Chromium on the box is this
  # one, `.override { enableWideVine = true; }` included.
  nixpkgs.overlays = [
    (final: prev: {
      chromium = import ./chromium-hybrid.nix {
        # final, not prev: the stdenv's own overrides (coreutils, glibc, ...)
        # land after overlays, so prev's are other derivations than the box's.
        pkgs = final;
        stockChromium = prev.chromium;
        extraGnFlags = {
          use_av1_hw_decoder = true;
          # Not needed on a TV box. Printing and the PDF viewer can't go:
          # chrome/test's interactive_ui_tests list print_preview
          # unconditionally, which asserts enable_print_preview, and that is
          # enable_printing && enable_pdf (Chromium 158). GN fails otherwise.
          enable_hangout_services_extension = false;
        };
        # No CUPS: nixpkgs' own switch, which turns off use_cups.
        cupsSupport = false;
      };
    })
  ];

  # --- Boot ------------------------------------------------------------------
  # U-Boot (written raw at sector 64 by the image) reads extlinux.conf from the
  # root partition. common.nix enables systemd-boot for the x86 fleet.
  boot.loader = {
    systemd-boot.enable = lib.mkForce false;
    efi.canTouchEfiVariables = lib.mkForce false;
    grub.enable = false;
    generic-extlinux-compatible.enable = true;
  };
  hardware.deviceTree.name = "rockchip/rk3576-h96-max-m9.dtb";

  boot.kernelPackages = kernelPackages;
  boot.kernelParams = [
    "console=ttyS0,1500000n8"
    "console=tty1"
    # The Bluetooth UART is uart4, which its DT alias makes ttyS4. nixpkgs builds
    # SERIAL_8250_RUNTIME_UARTS=4, so line 4 doesn't exist and the driver hands
    # uart4 ttyS1 instead, and the attach service never finds its port.
    "8250.nr_uarts=8"
    # A core suspended into the DT CPU_SLEEP state can miss its wakeup with
    # rkbin's BL31. Drop once BL31 (or TF-A) delivers core-off wakeups reliably.
    "cpuidle.off=1"
  ];

  # nixpkgs' default initrd module list is x86-and-generic-arm shaped and names
  # modules this kernel builds in or lacks. eMMC, PMIC and regulators are built in
  # (kernel.nix), so the initrd needs only what mounts ext4 off the eMMC.
  # mkForce because the sd-image module (./image.nix) imports nixpkgs'
  # profiles/all-hardware.nix, which adds ~90 initrd modules for every class of
  # machine (SCSI RAID, SATA, x86...) -- most of which this trimmed kernel
  # doesn't build. Both of these are built in; listing them costs nothing.
  boot.initrd.includeDefaultModules = false;
  boot.initrd.availableKernelModules = lib.mkForce [ "mmc_block" "ext4" ];
  boot.initrd.kernelModules = lib.mkForce [ ];

  # all-hardware.nix also turns on all of linux-firmware. Nothing on this board
  # loads from it (the Wi-Fi/BT blobs ship with the aic8800 module), and it is
  # hundreds of MB on a 32 GB eMMC.
  hardware.enableRedistributableFirmware = lib.mkForce false;

  # --- Wi-Fi / Bluetooth (AIC8800D80) ------------------------------------------
  boot.extraModulePackages = [ config.boot.kernelPackages.aic8800 ];
  boot.kernelModules = [ "aic8800_bsp" "aic8800_fdrv" ];
  boot.extraModprobeConfig = ''
    options aic8800_fdrv custregd=0
    options cfg80211 ieee80211_regdom=US
  '';

  hardware.bluetooth.enable = true;
  # The remote is Bluetooth, so the adapter must come up on every login. Plasma's
  # bluedevil defaults to restoring the adapter's last power state, and once it
  # saved "off" (2026-12-05, the session was restarted mid-test) the remote was
  # dead from the next login on. Set at the system level, under the user's
  # bluedevilglobalrc, which only holds that saved state; [$i] stops a stray
  # settings click from changing it.
  environment.etc."xdg/bluedevilglobalrc".text = ''
    [General][$i]
    launchState=enable
  '';
  systemd.services.aic8800-bluetooth = {
    description = "AIC8800D80 Bluetooth (UART HCI on ttyS4)";
    before = [ "bluetooth.service" ];
    wants = [ "bluetooth.service" ];
    after = [ "systemd-modules-load.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = btAttach;
      Restart = "on-failure";
      RestartSec = 2;
    };
  };

  # --- Power ------------------------------------------------------------------
  # `deep` never resumes on this board, and nothing we have wakes it from s2idle
  # either (tested 2026-12-04: neither the BT remote nor a USB keyboard), so any
  # suspend means unplugging the box. Ignoring the keys wasn't enough: on first
  # boot Plasma's PowerDevil idle timer suspended it after ~17 minutes. So forbid
  # sleep outright -- logind refuses, and PowerDevil sees CanSuspend=no and drops
  # the action from its timers and menus. Revisit if BT wake ever works.
  systemd.sleep.settings.Sleep = {
    AllowSuspend = "no";
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };
  services.logind.settings.Login = {
    HandlePowerKey = "ignore";
    HandlePowerKeyLongPress = "ignore";
    HandleSuspendKey = "ignore";
  };

  # --- Remote -----------------------------------------------------------------
  # The bundled BLE remote ("Bluetooth remote", 2b54:1600). OK arrives as
  # KEY_SELECT, which Qt does not treat as activate; the four app buttons arrive
  # unmapped. prog1..4 = YouTube, Netflix, Prime Video, Google Play, for binding
  # to launchers.
  services.udev.extraHwdb = ''
    evdev:input:b0005v2B54p1600*
     KEYBOARD_KEY_c0041=enter
     KEYBOARD_KEY_c0056=prog1
     KEYBOARD_KEY_c003b=prog2
     KEYBOARD_KEY_c003d=prog3
     KEYBOARD_KEY_c003e=prog4
  '';
  # Every button arrives on the remote's "Consumer Control" node, which also
  # advertises absolute axes, so udev's input_id calls it a tablet pad. libinput
  # then treats it as a drawing tablet's button pad, KWin reports keyboard=false
  # for it, and every press is dropped. Reclassify it as a keyboard -- on the
  # parent input* node too: libinput reads the tags from the event node *and*
  # its parent, and input_id tags both.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="input*|event*", ATTRS{id/vendor}=="2b54", ATTRS{id/product}=="1600", ENV{ID_INPUT_TABLET}="", ENV{ID_INPUT_TABLET_PAD}="", ENV{ID_INPUT_KEYBOARD}="1"
  '';

  # --- Graphics ---------------------------------------------------------------
  # Mali-G52 MC3 is driven by mainline panfrost; Mesa is the whole userspace.
  hardware.graphics.enable = true;

  # 4 GB of RAM.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  system.build.uboot = uboot;

  # kernel.nix sets ignoreConfigErrors (the trimmed config makes many of
  # nixpkgs' common-config entries moot), so an option of ours that Kconfig can't
  # honour would only be a warning. Fail the system build instead.
  system.checks = [
    (cross.buildPackages.runCommand "h96-max-m9-kernel-config-check" { } ''
      cfg=${kernel.configfile}
      fail=0
      need() { # need SYMBOL y|ym
        val=$(sed -n "s/^CONFIG_$1=//p" $cfg)
        case "$2:$val" in
          y:y | ym:y | ym:m) ;;
          *) echo "CONFIG_$1 is '$val', want $2"; fail=1 ;;
        esac
      }
      # Root filesystem path: built in, so the initrd needs no board modules.
      for s in SPI_ROCKCHIP MFD_RK8XX_SPI REGULATOR_RK808 MMC MMC_BLOCK MMC_SDHCI \
               MMC_SDHCI_PLTFM MMC_SDHCI_OF_DWCMSHC EXT4_FS ARCH_ROCKCHIP; do need $s y; done
      # Everything else the board uses.
      for s in DWMAC_ROCKCHIP MMC_DW_ROCKCHIP DRM_ROCKCHIP ROCKCHIP_VOP2 ROCKCHIP_DW_HDMI_QP \
               PHY_ROCKCHIP_SAMSUNG_HDPTX PHY_ROCKCHIP_USBDP PHY_ROCKCHIP_NANENG_COMBO_PHY \
               PHY_ROCKCHIP_INNO_USB2 USB_DWC3 DRM_PANFROST DRM_DW_HDMI_QP_CEC MEDIA_CEC_RC \
               VIDEO_ROCKCHIP_VDEC SND_SOC_ROCKCHIP_SAI SND_SOC_ROCKCHIP_SPDIF SND_SOC_HDMI_CODEC \
               SND_SIMPLE_CARD IR_GPIO_CIR IR_NEC_DECODER LIRC BT BT_HCIUART BT_HCIUART_H4 UHID \
               INPUT_UINPUT CFG80211 ROCKCHIP_THERMAL ROCKCHIP_SARADC SYSCON_REBOOT_MODE \
               INPUT_RK805_PWRKEY KEYBOARD_GPIO \
               NF_TABLES NFT_COMPAT NFT_CT NFT_NAT NFT_MASQ NFT_FIB_INET NF_NAT \
               IP_NF_MATCH_RPFILTER IP6_NF_MATCH_RPFILTER NETFILTER_XT_TARGET_LOG \
               NETFILTER_XT_MATCH_PKTTYPE NETFILTER_XT_MARK TUN; do need $s ym; done
      [ $fail = 0 ] && touch $out
    '')
  ];
}
