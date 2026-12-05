# Mainline U-Boot for the H96 MAX M9: generic-rk3576_defconfig plus boot2deb's
# rk3576-display series -- HDMI console and USB keyboard (so a broken boot is
# recoverable on the TV with no UART), `reboot loader`/`reboot ums`, the AV-jack
# download key, and the clock/timer/USB fixes the SoC needs.
#
# nixpkgs' U-Boot (2026.10) and rkbin blobs (bl31 v1.25, DDR v1.13) are
# byte-for-byte what boot2deb's forky.lock pins, so this is their shipped
# bootloader built by us.
#
# Output: u-boot-rockchip.bin, written raw at sector 64 of the eMMC (the image
# does this; see default.nix).
{ buildUBoot, rkbin, sources }:
let
  # series/rk3576-display.toml, in its apply order.
  series = [
    "0001-rockchip-enter-rockusb-loader-mode-on-BOOT_LOADER-re.patch"
    "0026-rockchip-rk3576-generic-enable-preboot-for-the-reboo.patch"
    "0002-rockchip-rk3576-generic-enable-SARADC-download-key.patch"
    "0003-rockchip-match-the-SARADC-by-driver-not-by-node-name.patch"
    "0025-rockchip-widen-the-download-key-ADC-window-for-12-bi.patch"
    "0004-rockchip-rk3576-generic-build-the-maskrom-USB-boot-i.patch"
    "0005-arm64-emit-the-current-phase-s-text-base-in-_TEXT_BA.patch"
    "0006-rockchip-rk3576-generic-enable-USB-host-storage-and-.patch"
    "0007-clk-rockchip-rk3576-handle-the-HDMITX-VO0-and-HDPTX-.patch"
    "0008-power-domain-add-a-Rockchip-RK3576-PMU-power-domain-.patch"
    "0009-phy-rockchip-add-Samsung-HDPTX-HDMI-TMDS-PHY-driver.patch"
    "0010-video-rockchip-add-DW-HDMI-QP-bridge-for-RK3576.patch"
    "0011-video-rockchip-add-VOP2-display-controller-for-RK357.patch"
    "0012-rockchip-rk3576-generic-enable-the-HDMI-display-stac.patch"
    "0013-rockchip-rk3576-generic-give-autoboot-an-interruptib.patch"
    "0016-rockchip-rk3576-mux-the-console-over-serial-and-vidc.patch"
    "0017-phy-rockchip-inno-usb2-mirror-the-kernel-s-RK3576-PH.patch"
    "0018-rockchip-rk3576-generic-run-USB-host-on-the-second-c.patch"
    "0020-usb-hub-poll-for-port-reset-completion-instead-of-re.patch"
    "0021-usb-dwc3-mark-the-generic-host-as-DMA-active-for-OS-.patch"
    "0022-clk-rockchip-rk3576-run-the-SoC-clock-bring-up-at-SP.patch"
    "0023-clk-rockchip-rk3576-keep-the-CNTPCT-source-on-the-24.patch"
  ];
in
buildUBoot {
  defconfig = "generic-rk3576_defconfig";
  extraPatches = map (p: "${sources.patches}/rk3576/uboot/${p}") series;
  env = {
    BL31 = "${rkbin}/bin/rk35/rk3576_bl31_v1.25.elf";
    ROCKCHIP_TPL = rkbin.TPL_RK3576;
  };
  filesToInstall = [ "u-boot-rockchip.bin" ];
  extraMeta.platforms = [ "aarch64-linux" ];
}
