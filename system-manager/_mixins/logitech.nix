{ config, lib, pkgs, ... }:
let
  cfg = config.programs.solaar;
in
{
  # system-manager counterpart of nixos/_mixins/hardware/logitech.nix, named to
  # match `programs.solaar.enable` so a host reads the same either way. NixOS
  # splits this across programs.solaar (the package) and
  # hardware.logitech.wireless (ltunify plus pkgs.logitech-udev-rules, which is
  # Solaar's own rules file split out); system-manager has neither, so both
  # halves live here.
  #
  # The rules grant raw hidraw access to Logitech receivers and devices (USB
  # and Bluetooth) through the uaccess tag alone -- the plugdev line upstream
  # ships is commented out -- so unlike the QMK rules there is no group to
  # create for udev to keep the line.
  options.programs.solaar = {
    enable = lib.mkEnableOption "Solaar, the open source driver for Logitech devices";
    package = lib.mkPackageOption pkgs "solaar" { };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package pkgs.ltunify ];

    # Upstream's name and number: 42- sorts before systemd's 73-seat-late.rules,
    # which is what applies the uaccess ACL. Copied at 0644 rather than
    # symlinked, for the same reasons as ./qmk.nix: udev warns on the 0555
    # store file, and a copy gets an etc_t relabel from ./selinux.nix.
    environment.etc."udev/rules.d/42-logitech-unify-permissions.rules" = {
      source = "${pkgs.logitech-udev-rules}/etc/udev/rules.d/42-logitech-unify-permissions.rules";
      mode = "0644";
      replaceExisting = true;
    };
  };
}
