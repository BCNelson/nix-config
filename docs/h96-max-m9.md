# H96 Max M9 → NixOS + Plasma Bigscreen

Plan written 2026-12-03, before the box arrived. The box is **tango-1**.

## Current state (2026-12-04)

What was built, replacing parts of the plan below where they differ:

- **Board support:** `nixos/_mixins/hardware/h96-max-m9/`. Pinned boot2deb sources (`sources.nix`), kernel,
  U-Boot (`rk3576-display` series), the aic8800 driver + firmware, the BT attach unit, the remote
  hwdb, s2idle with every power key ignored, and the eMMC image (`image.nix`).
- **Kernel:** nixpkgs `linux_7_3` with `rk3576-fixes` and the board DTS, **trimmed**. `autoModules`
  is off and the base is arm64 `defconfig`. Every non-Rockchip platform is off, and so are PCI,
  other GPUs, in-tree Wi-Fi, other Ethernet vendors, network filesystems, ACPI and MTD (chosen from
  a timed build: 186 → ~125 CPU-min of compiles). It cross-compiles from x86_64. A build-time check
  (`system.checks`) fails the build if a board-critical option drops out of the config. Not pinned:
  it rebuilds whenever nixpkgs moves its toolchain. 7.4 (4K60) is still future work.
- **Updates (option B):** romeo builds tango's closure (`nixos/romeo/services/thinClientBuilder.nix`,
  `prebuiltHosts`, with aarch64 binfmt on romeo), signs it into `nixcache.nel.family` (LAN-only)
  and writes `thin-clients/tango-1.json`. tango runs only `services.bcnelson.thinClient`: it
  fetches and switches, never builds (`max-jobs = 0`), and has no auto-update.
- **Desktop:** `desktop = "bigscreen"` (`nixos/_mixins/roles/desktop/bigscreen.nix`), Plasma 6 plus the
  `plasma-bigscreen-wayland` session with autologin. bcnelson's workstation home profile is left out.
- **Image:** `nix build .#nixosConfigurations.tango-1.config.system.build.sdImage`, uncompressed;
  flash it with `dd` over `ums` (see "When it arrives").
- **Host key:** `hosts/data/tango-1.nix` holds the real key, taken at first boot (2026-12-04).
- **Flashed 2026-12-04.** `reboot ums` / `reboot loader` from boot2deb's Debian did *not* reach
  sierra (it booted straight back to Debian). The AV-button maskrom route worked.
  What first boot taught us:
  - romeo's closure differed from the image's, so tango pulled it on its first poll. The update
    path works end to end.
  - **The firewall failed:** "Failed to initialize nft". With `autoModules` off, nothing enabled
    `NF_TABLES`. Now set in `kernel.nix`, and the config check requires it. The legacy `IP_NF_*`
    tables stay off; iptables-nft doesn't need them.
  - **BT never attached:** nixpkgs' `SERIAL_8250_RUNTIME_UARTS=4` made uart4 ttyS1, not ttyS4.
    Fixed with `8250.nr_uarts=8`.
  - **The root partition didn't grow:** nixpkgs' `expand-root-partition` parses the partition
    number from `lsblk`'s padded MAJ:MIN column (`'2  '`), which `sfdisk` rejects. It only runs on
    first boot, so we grew it by hand (`sfdisk -N2` + `partx -u` + `resize2fs`). Fix it before
    flashing another image.
  - The image's bcnelson password is the repo's placeholder `bcnelson_init_password`, because
    flashing skips the install script that forces a change. Change it on first login.
  - **Plasma suspended it** after ~17 min idle (PowerDevil), and nothing wakes it. logind now
    forbids all sleep (`AllowSuspend=no` etc.).
  - **Bigscreen came up empty:** the homescreen applet imports `org.kde.kdeconnect`, so the role now
    enables `programs.kdeconnect`.
  - **The remote's buttons were ignored:** its Consumer Control node (keys plus `ABS_VOLUME`) gets
    tagged as a tablet pad by udev's `input_id`, on the event node *and* its parent `input*` node.
    libinput reads both. The udev rule in the board module untags both and marks it a keyboard.
    Re-pair the remote after a reflash (agent `NoInputNoOutput`, one `bluetoothctl` session).
  - wheel has passwordless sudo on tango.
  - No SSH keys are authorised fleet-wide; tango joins Tailscale (`roles/tailscale.nix`, login link
    via ntfy) like other hosts.
- **Follow-ups:** closure size (8.6 GiB), glibc-locales and two Rust crates that build under
  emulation, BT wake, and hardware video decode. 8-bit AV1 decodes in hardware through our
  VDPU383 `rkvdec` patch (FFmpeg/mpv; Chromium needs a rebuild), and VP9 still needs a backend:
  see docs/rk3576-av1.md.

## The hardware

| | |
|---|---|
| SoC | Rockchip **RK3576**: 4× Cortex-A72 @ 2.2 GHz + 4× A53, 8 nm |
| GPU | Mali-G52 MC3 (Bifrost) → mainline **panfrost** + Mesa, GLES 3.1, **no Vulkan** |
| RAM / storage | LPDDR4X (2–8 GB variants), eMMC 5.1 (16–128 GB). **No SD slot** (pads depopulated) |
| Network | GMAC0 + RTL8211F (RGMII), **AIC8800D80** SDIO Wi-Fi 6 + UART Bluetooth |
| USB | blue USB 3.0 port = `drd0` (OTG; the **flashing port**); black ports = `drd1` behind a USB 2.0 hub (the bundled RF remote's dongle sits on it) |
| Other | HDMI 2.1 TX (dw-hdmi-qp), CEC, IR receiver, S/PDIF, 3.5 mm analog, NPU |
| Debug | unpopulated 3-pin UART header inside, **1500000 baud** |
| Buttons | none besides a recessed one inside the AV jack |

The M9S is the same board.

## Prior art we build on

**gregordinary/boot2deb** (GPL-3.0) is a complete mainline Debian port for exactly this box:
kernel 7.3.3, U-Boot v2026.10 + rkbin `rk3576_bl31_v1.25.elf` /
`rk3576_ddr_lp4_2112MHz_lp5_2736MHz_v1.13.bin`. Everything we need is in that repo:

- DTS: `devices/h96-max-m9/dts/rk3576-h96-max-m9.dts` (+ `-npu.dts`). Not upstream.
- Kernel patches: `github.com/gregordinary/patches`, `rk3576/kernel/1xx-*.patch`
  (the GPU power-domain regulator fix, which prevents an SError at boot; the SAI routing
  fix that makes analog audio work; the VDPU383 H.264 warm-up erratum workaround; cache
  and GPIO alias DT fixes).
- U-Boot patches: same repo, `rk3576/uboot/00xx-*.patch`. These add the **HDMI console +
  USB keyboard in U-Boot**, the SARADC download key (AV-jack button → maskrom), and
  `reboot loader` / `reboot ums`.
- Wi-Fi: `kmods/aic8800.toml`, which builds `radxa-pkg/aic8800` (SDIO subdir) with its
  patch series, `CONFIG_FDRV_NO_REG_SDIO=y CONFIG_AIC8800_BTLPM_SUPPORT=n`, plus 3 local
  patches (0003 is required for s2idle resume). Firmware comes from the same repo under
  `aic8800_fw/SDIO/aic8800D80/`.
- Board runtime glue: `devices/h96-max-m9/overlay/` (BT attach script, IR keymap
  `h96.toml`, CEC units, s2idle pin, power-key policy, WirePlumber names).
- Release `20261005-snapshot`: `h96-max-m9-util-u-boot-rockchip-maskrom.bin` (RAM-only
  rescue U-Boot, with HDMI, keyboard, ethernet, `ums`) and `h96-max-m9-forky.img.xz`.
- Docs: `docs/src/boards/h96-max-m9.md`, `docs/src/reference/rk3576-uboot-images.md`.

Verified working on their unit: HDMI (with hotplug/EDID), GPU, ethernet, Wi-Fi 2.4/5 GHz,
BT (A2DP), s2idle suspend/resume, IR, the bundled remote, CEC, HDMI/S-PDIF audio, HEVC
and H.264 HW decode (v4l2-request), and USB 3 on the blue port.

## Limits we accept up front

- ~~HDMI tops out at 4K30~~ **4K60 is fixed in Linux 7.4.** The 7.3 cap was
  dw-hdmi-qp lacking SCDC scrambling / high TMDS clock ratio, so every mode above 340 MHz was
  rejected. Cristian Ciocaltea's series (v12) merged as `046dbe428a69` "drm/bridge:
  dw-hdmi-qp: Add HDMI 2.0 scrambling support" and is in **v7.4-rc1**. It allows TMDS up to 600 MHz
  (4K60 RGB 8-bit). The same merge carries RK3576 HPD fixes (`Mask RK3576 HPD IRQ in io_init`,
  among others). The RK3576 dtsi already gives the VOP the `pll_hdmiphy0` dclk source, and VP0's
  max output is 4096×2304, so no DT work is needed. Caveats:
  - The Tested-by credits are all RK3588 boards. RK3576 shares the IP and PHY but is untested
    by the author, so we'd be the test.
  - 4K60 **10-bit/HDR** needs YCbCr 4:2:0/4:2:2 output. That's the "color format" connector
    property series (v17, June 2026), which is **not merged** as of 7.4-rc5.
  - The cable must be High Speed/Premium, and the TV input often needs "HDMI Enhanced/UHD Color" switched on.
  - Can a Mali-G52 MC3 composite a 4K Plasma scene at 60 fps? Unknown. If it can't, run
    1440p60/1080p60 and let the TV upscale.
- **Deep sleep doesn't resume**. Use s2idle (`SuspendState=freeze`). There is no RTC, and
  the remote's POWER key (gpio-keys) is the wake source.
- **`cpuidle.off=1` is required.** With the rkbin BL31, cores can miss wakeups.
- **No Vulkan, no HW encode.** HW decode needs FFmpeg with Kwiboo's v4l2-request
  patches, which aren't upstream. Software decode handles 1080p H.264 easily and 4K
  HEVC at ~53 fps across all 8 cores.
- The NPU works at the kernel level only. No userspace exists, so we ignore it.
- AIC8800 firmware has **no stated license**. That's fine for our own box, but we never
  push it to a public cache.

## Before it arrives (agent work, no hardware needed)

1. **Flake plumbing for aarch64.** `libx.mkHost` has no `system` argument, and every host is
   x86_64. Add `system ? "x86_64-linux"` and pass it through (flake-utils-plus `hosts.<n>.system`).
   Check that `nixos/_mixins` has nothing x86-only (microcode, Steam, etc.) that needs gating
   on `pkgs.stdenv.hostPlatform.isx86_64`.
2. **`pkgs/h96-max-m9/`** (or `pkgs/rk3576/`):
   - `uboot.nix`: `buildUBoot { defconfig = "generic-rk3576_defconfig"; extraPatches = <boot2deb rk3576 + display series>; env.BL31 = "${rkbin}/bin/rk35/rk3576_bl31_v1.25.elf"; env.ROCKCHIP_TPL = rkbin.TPL_RK3576; filesToInstall = [ "u-boot-rockchip.bin" ]; }`.
     nixpkgs ships U-Boot 2026.10 (the version boot2deb validates on) and `rkbin.TPL_RK3576`.
     It has no `BL31_RK3576` passthru, so reference the file directly. TF-A `plat=rk3576` is
     upstream (2.13+) and is a later swap if we want a source-built BL31.
   - `dtb`: the two DTS files, vendored with attribution. Add them to the kernel via a patch
     that drops them into `arch/arm64/boot/dts/rockchip/` and adds a Makefile line, so the
     kernel build produces the DTB and NixOS installs it.
   - `aic8800.nix`: kernel module (`kernel.moduleBuildDependencies`, `KSRC`, the make args
     above) + a separate firmware derivation.
3. **Kernel**: `linuxPackagesFor (linux_7_3.override …)` with the `rk3576-fixes` patches
   + DTS patch + config: `ROCKCHIP_*` drivers built in (eMMC `MMC_SDHCI_OF_DWCMSHC`,
   `PHY_ROCKCHIP_*`, `DRM_ROCKCHIP`, `ROCKCHIP_DW_HDMI_QP`, `DRM_DW_HDMI_QP_CEC`,
   `MEDIA_CEC_RC`, `IR_GPIO_CIR`, `VIDEO_ROCKCHIP_VDEC`). Copy their `fragments/soc/rk3576.config`
   and `fragments/device/h96-max-m9.config` instead of guessing.
   **Target 7.4** for 4K60. nixpkgs has `linux_testing` = 7.4-rc5 now; switch to
   `linux_7_4` / `linux_latest` when it releases. boot2deb's series is against 7.3, so the
   `rk3576-fixes` patches need rebasing. The aic8800 driver needs a 7.4 build guard that
   radxa-pkg doesn't have yet (it stops at `fix-linux-7.3-build.patch`), and that's the
   likeliest snag. Fallback: run 7.3.y and backport the scrambling series. That's harder, because
   it also needs the DRM core `drm_connector_hdmi_{enable,disable}_scrambling` helpers.
4. **Image**: a `sd-image`-style raw disk image (`nixos/modules/installer/sd-card/sd-image.nix`
   works for eMMC too) with `boot.loader.generic-extlinux-compatible.enable = true`,
   `hardware.deviceTree.name = "rockchip/rk3576-h96-max-m9.dtb"`, and
   `sdImage.postBuildCommands = "dd if=${uboot}/u-boot-rockchip.bin of=$img seek=64 conv=notrunc"`.
   The first partition must start at or after 16 MiB so it clears U-Boot.
5. **Build strategy.** Kernel, U-Boot and the module **cross-compile** on x86
   (`pkgsCross.aarch64-multiplatform`, or `nixpkgs.buildPlatform`), because sierra's binfmt
   emulation is far too slow for a kernel. Everything else comes from cache.nixos.org
   (Hydra builds aarch64). Afterwards the box rebuilds natively (8 cores, ~1 h for a kernel),
   or we push its closure to attic on romeo.
6. **Desktop role**: `nixos/_mixins/roles/desktop/bigscreen.nix`, selected with `desktop = "bigscreen"`:
   - `services.desktopManager.plasma6.enable = true`
   - `services.displayManager.sessionPackages = [ pkgs.kdePackages.plasma-bigscreen ]` (6.8.3
     on unstable; nixpkgs has **no** NixOS option for it)
   - `services.displayManager.{sddm.enable, sddm.wayland.enable, autoLogin, defaultSession = "plasma-bigscreen-wayland"}`
   - `hardware.graphics.enable = true` (Mesa panfrost)
   - add the TV user to `input` for `plasma-bigscreen-inputhandler`, the built-in CEC +
     gamepad → keyboard daemon. libcec 8.1.7 is built with the Linux CEC API, so it should
     drive `/dev/cec0`.
7. **Board module** (`nixos/<host>/default.nix`), ported from boot2deb's overlay:
   - `boot.kernelParams = [ "cpuidle.off=1" "console=ttyS0,1500000" "console=tty1" ]`
     (check that ttyS0 is right against the DTS `stdout-path`)
   - `systemd.sleep.extraConfig = "SuspendState=freeze"`; logind `HandlePowerKey=suspend`
   - `aic8800` in `boot.extraModulePackages` + `hardware.firmware`; NetworkManager
   - BT: a systemd unit doing their `bt-attach` (gpioset BT_REG_ON, `hciattach` on ttyS4)
   - IR: `ir-keytable` unit loading `h96.toml` (NEC)
   - udev rule arming HID wakeup; WirePlumber card names
   - `zramSwap` on the 2/4 GB variants
8. `nix build` the image and toplevel. We can't boot-test without the box, but this catches
   eval and build errors.

## Shopping / bench list

- **USB-A ↔ USB-A cable** (data-capable). This is the only way to flash.
- USB keyboard (the U-Boot console is HDMI + keyboard on a black port)
- Ethernet cable to the LAN
- Fine tweezers or a jumper wire, for the eMMC test-pad short
- *Optional*: a 3.3 V USB-UART that does 1.5 Mbaud (CP2102N / FT232R / CH343; **not** CH340/PL2303),
  plus 3 header pins and a soldering iron. Only needed if a kernel won't come up on HDMI.

## When it arrives

1. **Inspect, no flashing.** Boot Android. In Settings → About, note RAM/storage size
   and the firmware build. Enable ADB and save its device tree and partition table for reference
   (`adb shell cat /sys/firmware/fdt > stock.dtb`, `adb shell cat /proc/partitions`).
   Confirm the Wi-Fi is AIC (`cat /sys/bus/sdio/devices/*/vendor`; AICSemi's SDIO ID is
   believed to be `0xc8a1`, but that's unverified, so compare with the stock DTB too).
   A different Wi-Fi chip means a different board revision, and the DTS may not fit.
2. **Enter maskrom.** With power off, plug the blue port into the laptop (A↔A), hold the
   AV-jack button with a toothpick, then apply power. `rkdeveloptool ld` should show `Maskrom` (or
   `Loader`). On newer stock firmware the button boots Android recovery instead. The fallback
   is to open the case and short the eMMC CLK test pad (solder side, by the `EMMC` silkscreen) to
   GND while powering on. The status LED glowing dim means maskrom.
3. **Start the rescue U-Boot in RAM**: `rkdeveloptool db h96-max-m9-util-u-boot-rockchip-maskrom.bin`.
   Its prompt appears on the TV. Then run `ums 0 mmc 0` in it.
4. **Back up the whole stock eMMC** from the laptop, where it shows up as `/dev/sdX`:
   `sudo dd if=/dev/sdX bs=4M status=progress | zstd -T0 > h96-stock.img.zst`.
   Don't use rockusb readback (it truncates at 32 MiB). Keep this backup: it's the only way back to Android.
5. **Known-good smoke test**: write boot2deb's `h96-max-m9-forky.img` the same way (`dd`),
   boot it, and confirm HDMI, ethernet, Wi-Fi and the remote. This separates "our unit is a
   different revision" from "our Nix config is wrong". It also installs their U-Boot, which
   makes the AV-jack button a dependable maskrom key from then on.
6. **Flash NixOS**: same path (maskrom or `reboot ums` → `ums` → `dd` our image). First boot goes
   to the TV. If it doesn't, the U-Boot HDMI console + keyboard is the debugger, then UART.
7. **Onboard as a host**: get `/etc/ssh/ssh_host_ed25519_key.pub` → `hosts/data/<host>.nix`,
   then the `add-host` skill: secrets rekey (human), `.agents/hosts.json`, and auto-update
   settings. Initially auto-update should run rarely, or not at all, until a native kernel
   rebuild is proven.
8. **Tune**: set the output to 1080p60, run Bigscreen inputhandler CEC with the TV remote, and test BT
   pairing for a gamepad or headset. HW video decode (a patched FFmpeg for Kodi/mpv) is a separate later project.

## Our unit: what we found (2026-12-04)

- Firmware `RZX.V02.20260611.2049` (Android 14, vendor kernel 6.1.75). The stock DT claims
  "RK3576 EVB1 V10". eMMC is `Y2P032` (61,071,360 sectors), Wi-Fi is AIC8800D80 (SDIO `C8A1:0082`).
- **Ports: one blue USB 3.0 port (`drd0`) and one black USB 2.0 port (`drd1`), with no
  internal hub.** boot2deb's unit had a `1a86:8091` hub. The hub enumerates over USB and isn't
  described in the DT, so the DTS needs no change.
- **The remote is Bluetooth LE** (HID-over-GATT, "Bluetooth remote", `b0005 v2B54 p1600`),
  not boot2deb's RF dongle. It pairs with BlueZ (`agent NoInputNoOutput`, one persistent
  `bluetoothctl` session; a fresh pairing-mode press clears its old Android bond). Every key
  arrives on its "Consumer Control" input:
  - D-pad `c0042-c0045` → `KEY_UP/DOWN/LEFT/RIGHT`, Back `c0224` → `KEY_BACK`, Home `c0223` →
    `KEY_HOMEPAGE`, Menu `c0040`, Search/mic `c0221`, `c008f` → `KEY_GAMES`, Vol ± / Mute,
    Ch ± `c009c/d`, Power `c0030` → `KEY_POWER`.
  - **OK `c0041` → `KEY_SELECT`**, which Qt/Bigscreen probably won't treat as activate. Remap it to `enter`.
  - **App buttons are unmapped** (`KEY_UNKNOWN`): YouTube `c0056`, Netflix `c003b`,
    Prime Video `c003d`, Google Play `c003e`.
  ```nix
  services.udev.extraHwdb = ''
    evdev:input:b0005v2B54p1600*
     KEYBOARD_KEY_c0041=enter
     KEYBOARD_KEY_c0056=prog1
     KEYBOARD_KEY_c003b=prog2
     KEYBOARD_KEY_c003d=prog3
     KEYBOARD_KEY_c003e=prog4
  '';
  ```
  Bind `prog1..4` to launch apps (KDE global shortcuts).
- **Nothing wakes the box from s2idle on mainline.** Tested: neither the remote's Power key (BT) nor
  a USB keyboard (Dell, behind its own hub) wakes it, so recovery means cycling the power. The
  NixOS config must set `HandlePowerKey=ignore` (or map Power to CEC TV-standby) until BT
  host-wake (the AIC8800 wake GPIO as a wakeup source) is made to work.
- Flashing route that worked: A-to-A cable, blue port → a USB-A port on sierra. The AV-jack
  button + power gives the vendor **Loader** mode (not maskrom). Vendor rockusb `rl` reads are
  capped at 32 MiB (the rest comes back as 0xCC with no error). `rkdeveloptool rd 3` → maskrom
  → `db h96-max-m9-util-u-boot-rockchip-maskrom.bin` → `ums 0 mmc 0` on the TV, with the USB
  keyboard plugged in **before** U-Boot starts → `dd`.
- Stock backup: `~/h96/stock/h96-stock-emmc-full.img.zst` (verified, plus SHA256SUMS).
- boot2deb `h96-max-m9-forky` (kernel 7.2.9) boots, and everything works: ethernet, Wi-Fi,
  BT, panfrost, HDMI (4K listed), 3 sound cards, CEC, lirc, VDPU, NPU. USB 3 on the blue port
  enumerates at 5000M.

## Our unit: 4 GB RAM / 32 GB eMMC

- Enable `zramSwap` (zstd, ~50%). Keep heavy Bigscreen apps (the QtWebEngine browser) in mind.
- 32 GB holds a Plasma closure plus a few generations, but leaves no room for local
  kernel builds or a big store. Keep `generationRetention` tight.
- **The box should not build its own kernel.** 4 GB of RAM plus eMMC wear make that a bad
  trade. Build its closure elsewhere (x86 cross-build, or an aarch64 builder) and have it
  substitute from attic on romeo. That ties into the attic work in progress.
- Add a USB 3 SSD on the blue port later if the store gets tight.

## Open questions

- What hostname should it get, following the existing naming?

## Sources

- boot2deb: https://github.com/gregordinary/boot2deb (board doc, device toml, release `20261005-snapshot`)
- Patches: https://github.com/gregordinary/patches/tree/main/rk3576
- Armbian thread (403s to scripts; read it in a browser): https://forum.armbian.com/topic/40483-efforts-to-develop-firmware-for-h96-max-m9-rk3576-tv-box-8g128g/
- Vendor-kernel Armbian route (fallback): https://github.com/hongyanca/armbian-h96-max-m9
- Specs: https://androidpctv.com/h96-max-m9-rockchip-rk3576/
- U-Boot Rockchip docs: https://docs.u-boot-project.org/en/stable/board/rockchip/rockchip.html
- Plasma Bigscreen: https://invent.kde.org/plasma/plasma-bigscreen, Plasma 6.7 announcement https://kde.org/announcements/plasma/6/6.7.0/
