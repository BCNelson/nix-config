# Declarative config for the Pixel 9 Pro (caiman) running oscar-os, applied by
# the phone's controller (enabled in nixos/romeo/services/graphene-ota.nix):
#
#   oscar-rebuild pair                      # once, approve on the phone
#   oscar-rebuild plan   --flake .#caiman   # what would change
#   oscar-rebuild switch --flake .#caiman   # apply, approve on the phone
#
# Option reference: oscar-os docs/nix-modules.md and docs/design/app-catalog.md.
# Catalog apps (androidPkgs) are enabled per user under `programs`; one-off apps
# not in the catalog use android.apps / users.<u>.apps directly (herdr below).
{
  lib,
  pkgs,
  ...
}: let
  inherit (lib.android) sources;
in {
  # the rest of the daily phone's apps, through Aurora by default
  imports = [./caiman-apps.nix];

  android = {
    device = "caiman";

    time.automatic = true;

    # Sandboxed Google Play from the GrapheneOS App Store, for the `play` way
    # (oscar-os's catalog has no package for it yet). The App Store has no
    # unarchive, so the default method is `notify`: one tap on the phone.
    apps = {
      playServices = {
        package = "com.google.android.gms";
        store = "grapheneos";
        # Google's keys, read off a stock Pixel (without Play's source stamp)
        signerCertSha256 = ["5f2391277b1dbd489000467e4c2fa6af802430080457dce2f618992e9dfb5402"];
      };
      playStore = {
        package = "com.android.vending";
        store = "grapheneos";
        signerCertSha256 = ["7ce83c1b71f3d572fed04c8d40c5cb10ff75e6d87d9df6fbd53f0468c2905053"];
        after = [ (lib.android.refs.package { packageName = "com.google.android.gms"; }) ];
      };

      # herdr-android from its Forgejo releases (not in the catalog). The
      # pinned APK only installs it when it's missing; after that Obtainium
      # keeps it current, so the pin never needs bumping. Obtainium's
      # Forgejo source is called "Codeberg" internally.
      # caiman-apps.nix sends Play apps through Aurora; these stay on sandboxed Play: Tasker
      # is paid, and Bitwarden and ntfy are the Play `unarchive` tests
      bitwarden.store = "play";
      tasker.store = "play";
      ntfy.store = "play";

      herdr = {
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
    };

    users.owner = {
      display.darkMode = true;

      apps = {
        playServices = {};
        playStore = {};
        herdr = {};
      };

      programs = {
        # Obtainium `track`: Obtainium installs it, then it becomes home.
        kvaesitso = {
          enable = true;
          home = true;
        };
        # Play `unarchive` (needs sandboxed Play and a signed-in account).
        bitwarden = {
          enable = true;
          autofill = true;
        };
        tasker = {
          enable = true;
          grant.exactAlarms = false;
        };
      };

      # The image only picks the assistant on a phone's first boot, so the
      # controller sets it.
      roles.assistant = "dev.bcnelson.oscar.assist";
    };
  };
}
