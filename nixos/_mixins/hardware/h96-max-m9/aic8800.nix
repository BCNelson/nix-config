# AICSemi AIC8800D80 SDIO Wi-Fi: the out-of-tree driver from radxa's packaging
# repo, built the way boot2deb's kmods/aic8800.toml builds it (same patch subset,
# same make switches), against our kernel.
#
# The BSP loader reads its firmware with filp_open() from a compiled-in absolute
# path rather than through request_firmware(), so NixOS' firmware search path and
# its compression of hardware.firmware both miss it. Instead the firmware ships in
# this same output and the path compiled in is this store path: driver and blobs
# always match, and the firmware rides along in the closure with no
# hardware.firmware entry. fix-sdio-per-chip-firmware-path appends the chip's own
# subdirectory (aic8800D80) at request time.
{ lib, stdenv, kernel, kernelModuleMakeFlags, sources }:
let
  src = sources.aic8800;
  driverDir = "src/SDIO/driver_fw/driver/aic8800";

  # radxa's debian/patches, the subset boot2deb's kmods/aic8800.toml applies, in
  # its order (SDIO-only: the PCIe/USB/Allwinner/BT entries are irrelevant here).
  radxaPatches = [
    "fix-sdio-firmware-path.patch"
    "fix-sdio-fall-through.patch"
    "fix-linux-6.1-build.patch"
    "fix-linux-6.13-build.patch"
    "fix-linux-6.14-build.patch"
    "fix-linux-6.15-build.patch"
    "fix-linux-6.16-build.patch"
    "fix-linux-6.17-build.patch"
    "fix-linux-6.19-build.patch"
    "fix-vmalloc-not-include.patch"
    "fix-build-on-low-memory-devices.patch"
    "fix-linux-7.1-build.patch"
    "fix-linux-7.2-build.patch"
    "fix-sdio-per-chip-firmware-path.patch"
    "fix-linux-7.3-build.patch"
  ];

  # boot2deb's own: errors-only logging (0001, 0002) and 0003, which makes s2idle
  # resume survivable (without it the driver's bus threads touch SDIO after the
  # host suspends and resume hangs forever in __mmc_claim_host()).
  localPatches = [
    "0001-quiet-log-level.patch"
    "0002-quiet-bare-printk.patch"
    "0003-suspend-quiesce-sdio.patch"
  ];
in
stdenv.mkDerivation {
  pname = "aic8800";
  version = "0-unstable-${builtins.substring 0 8 src.rev}-${kernel.version}";
  inherit src;

  patches =
    map (p: "${src}/debian/patches/${p}") radxaPatches
    ++ map (p: "${sources.boot2deb}/kmods/aic8800/patches/${p}") localPatches;

  postPatch = ''
    fwRoot=$out/lib/firmware/aic8800_fw/SDIO
    grep -rl '/lib/firmware/aic8800_fw/SDIO' ${driverDir} \
      | xargs sed -i "s|/lib/firmware/aic8800_fw/SDIO|$fwRoot|g"
  '';

  nativeBuildInputs = kernel.moduleBuildDependencies;

  # kernelModuleMakeFlags, not kernel.makeFlags: the latter are for building the
  # kernel itself (O=, --eval=undefine ...) and break an out-of-tree build.
  makeFlags = kernelModuleMakeFlags ++ [
    "-C" driverDir
    "KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    # The direct-probe SDIO path: a registered-bus bind is rejected -EBUSY on
    # 7.1+, so wlan0 is never created otherwise.
    "CONFIG_FDRV_NO_REG_SDIO=y"
    # The BT low-power module needs the removed of_gpio.h; BT is a UART path here.
    "CONFIG_AIC8800_BTLPM_SUPPORT=n"
  ];
  buildFlags = [ "modules" ];

  # Kbuild's own modules_install, not a hand copy: it signs each module and
  # writes the <module>.ko.cer that NixOS' module aggregation now requires of
  # every module (as nixpkgs' broadcom-sta does). The driver's own `install`
  # target is the vendor's depmod-into-/lib/modules one. The later -C wins, so
  # make runs in the kernel's build dir with M= pointing back at the driver.
  installFlags = [
    "-C" "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "M=$(PWD)/${driverDir}"
    "INSTALL_MOD_PATH=$(out)"
  ];
  installTargets = [ "modules_install" ];

  postInstall = ''
    mkdir -p $out/lib/firmware/aic8800_fw/SDIO
    cp -r src/SDIO/driver_fw/fw/aic8800D80 $out/lib/firmware/aic8800_fw/SDIO/
  '';

  meta = {
    description = "AICSemi AIC8800 SDIO Wi-Fi driver and AIC8800D80 firmware";
    homepage = "https://github.com/radxa-pkg/aic8800";
    license = lib.licenses.gpl2Only; # driver; firmware licence unstated
    platforms = [ "aarch64-linux" ];
  };
}
