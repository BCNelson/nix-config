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
{
  lib,
  pkgs,
  ...
}: let
  inherit (lib.android) sources;
in {
  android = {
    device = "caiman";

    time.automatic = true;

    # herdr-android from its Forgejo releases. The pinned APK only installs it
    # when it's missing (no touch on the phone); after that Obtainium keeps it
    # current, so the pin never needs bumping and is never installed over a
    # newer release. Obtainium's Forgejo source is called "Codeberg"
    # internally; overrideSource points it at git.bcnelson.dev, which it
    # would otherwise scrape as a generic HTML page. Needs a controller from
    # oscar-os 6bd6746 or later (older ones reject the key).
    apps.herdr = {
      package = "dev.bcnelson.herdr";
      source = sources.forgejoRelease {
        inherit (pkgs) fetchurl;
        host = "git.bcnelson.dev";
        owner = "bcnelson";
        repo = "herdr-android";
        tag = "v0.3.11";
        asset = "herdr-android.apk";
        hash = "sha256-TiuAJtfOKlA/Ir9LAnBsjsDuinirj9XcdTCs5LP3FXU=";
        updater = "dev.imranr.obtainium";
      };
      # Release signing key (CN=Bradley Nelson, O=bcnelson); every release
      # must keep it or Android refuses the update.
      signerCertSha256 = ["25660579710c2b258d4a57de745b0f780385ce04cd576d67f54233f8b072381f"];
      obtainium = {
        url = "https://git.bcnelson.dev/bcnelson/herdr-android";
        track = true;
        overrideSource = "Codeberg";
        # each release has exactly this one APK asset
        settings.apkFilterRegEx = "^herdr-android\\.apk$";
      };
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
