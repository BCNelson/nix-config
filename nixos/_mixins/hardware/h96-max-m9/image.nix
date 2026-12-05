# The flashable eMMC image: `nix build .#nixosConfigurations.<host>.config.system.build.sdImage`.
#
# nixpkgs' sd-image layout, which is also the installed system's layout (the root
# partition is found by label and grown to fill the eMMC on first boot), with
# U-Boot written raw ahead of the first partition. The RK3576 BootROM reads
# idbloader at sector 64 (32 KiB) and u-boot.itb at 8 MiB; u-boot-rockchip.bin
# is both, packed at those offsets, so one write at sector 64 lays them down. The
# first partition starts at 16 MiB to clear it.
#
# Flash it from a laptop with U-Boot's `ums 0 mmc 0` (docs/h96-max-m9.md):
#   sudo dd if=<image>.img of=/dev/disk/by-id/usb-Linux_UMS_disk_0_... bs=4M conv=fsync
{ config, modulesPath, ... }:
{
  imports = [ (modulesPath + "/installer/sd-card/sd-image.nix") ];

  sdImage = {
    # The image tools are aarch64 binaries, so on an x86 builder zstd runs under
    # binfmt emulation: slow, for an image that's dd'd once and thrown away.
    compressImage = false;
    firmwarePartitionOffset = 16;
    # The FAT partition exists for Raspberry Pi firmware; nothing here reads it.
    populateFirmwareCommands = "";
    populateRootCommands = ''
      mkdir -p ./files/boot
      ${config.boot.loader.generic-extlinux-compatible.populateCmd} -c ${config.system.build.toplevel} -d ./files/boot
    '';
    postBuildCommands = ''
      dd if=${config.system.build.uboot}/u-boot-rockchip.bin of=$img seek=64 conv=notrunc
    '';
  };
}
