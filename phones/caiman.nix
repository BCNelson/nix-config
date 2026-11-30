# Declarative config for the Pixel 9 Pro (caiman) running oscar-os, applied by
# the phone's controller (enabled in nixos/romeo/services/graphene-ota.nix):
#
#   oscar-rebuild pair                      # once, approve on the phone
#   oscar-rebuild plan   --flake .#caiman   # what would change
#   oscar-rebuild switch --flake .#caiman   # apply, approve on the phone
#
# Option reference: oscar-os docs/nix-modules.md. A first, deliberately small
# test: device settings and the oscar-os apps' roles, nothing that needs a
# secret (so no android.recipient yet) or installs a third-party app.
_: {
  android = {
    device = "caiman";

    time.automatic = true;

    users.owner = {
      display.darkMode = true;

      # Preinstalled by the image (assist.enable / launcher.enable), but the
      # image only picks the assistant on a phone's first boot and has no
      # default-home setting at all, so the controller sets both roles.
      roles = {
        assistant = "dev.bcnelson.oscar.assist";
        home = "dev.bcnelson.oscar.launcher.release";
      };
    };
  };
}
