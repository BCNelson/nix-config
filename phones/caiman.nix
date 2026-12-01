# Declarative config for the Pixel 9 Pro (caiman) running oscar-os, applied by
# the phone's controller (enabled in nixos/romeo/services/graphene-ota.nix):
#
#   oscar-rebuild pair                      # once, approve on the phone
#   oscar-rebuild plan   --flake .#caiman   # what would change
#   oscar-rebuild switch --flake .#caiman   # apply, approve on the phone
#
# Option reference: oscar-os docs/nix-modules.md. Device settings, the oscar-os
# apps' roles, and herdr-android; nothing that needs a secret yet (so no
# android.recipient).
{pkgs, ...}: {
  android = {
    device = "caiman";

    time.automatic = true;

    # herdr-android, pinned to its Forgejo release APK: the daemon installs it
    # with no touch on the phone, and reinstalls when the pin changes. Bump by
    # changing the tag and hash (`oscar-rebuild apk-info --flake .#caiman <url>`
    # prints package and signer for a new APK).
    #
    # Not handed to Obtainium: tracking a self-hosted Forgejo needs Obtainium's
    # per-app `overrideSource = "Codeberg"` (its Forgejo source), and oscar-os's
    # obtainiumApp primitive doesn't write that field yet. Without it Obtainium
    # falls back to scraping git.bcnelson.dev as a generic HTML page.
    apps.herdr = let
      tag = "v0.3.11";
    in {
      package = "dev.bcnelson.herdr";
      source.artifact = pkgs.fetchurl {
        url = "https://git.bcnelson.dev/bcnelson/herdr-android/releases/download/${tag}/herdr-android.apk";
        hash = "sha256-TiuAJtfOKlA/Ir9LAnBsjsDuinirj9XcdTCs5LP3FXU=";
      };
      # Release signing key (CN=Bradley Nelson, O=bcnelson); every release
      # must keep it or Android refuses the update.
      signerCertSha256 = ["25660579710c2b258d4a57de745b0f780385ce04cd576d67f54233f8b072381f"];
    };

    users.owner = {
      display.darkMode = true;

      apps.herdr = {};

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
