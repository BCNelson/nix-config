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

      # Aurora Store test: a Play app installed through Aurora (anonymous
      # sign-in, no Google account). Not in the catalog, so the identity is
      # declared here: M66B signs NetGuard with the same faircode.eu key on
      # GitHub and Play (read off the v2.337 GitHub release APK).
      netguard = {
        package = "eu.faircode.netguard";
        store = "aurora";
        label = "NetGuard";
        signerCertSha256 = ["e4a260a2dce7b7af23ee919c489e15fd0102b93f9e7c9d82b09c0b395000e4d4"];
        signingCertificates = ["MIICyzCCAbOgAwIBAgIEDuoQczANBgkqhkiG9w0BAQsFADAWMRQwEgYDVQQKEwtmYWlyY29kZS5ldTAeFw0xNTEwMjQxMzEwMDNaFw00MDEwMTcxMzEwMDNaMBYxFDASBgNVBAoTC2ZhaXJjb2RlLmV1MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAzr/6I/CnDtq/+s68lbqz6HRr9p2+bxb2KKba3twQ0Dcemscn80ocGSNin+CiMIw189S8HQXkkfQ91w0l3PD8kUWCDV3BFVJLRh5VNbCEy39FpxAWaZlr7Ole5VWIJecLDZ9VCDwQPFLGDfJo/l5HDebSXiPEsfSVuVL9XZtJtxMtm38RpOtMPg8p1OBTNbEisY5yhs9pTtMKOznEYCsB0wfUp449A7RpfvtMnUwgskZd9pBc5TWZ792BEXcgkVSurzouPXvLgq5Te9NWh/REbwZfyAgRioY/k7nvrD4Rln+xdrK6W28Mva3ZyR18JvktGCMZ+XjT/KovXNLxCZi+IQIDAQABoyEwHzAdBgNVHQ4EFgQU5ZfcstI5ZO5zwz0es+P987yw3XIwDQYJKoZIhvcNAQELBQADggEBAG04CVrQNG5ecNTemVf//q8Jv5EVMCCLERba0eaYCifW8ap01lL4aQTtjLb0A/d9s8xvyEu3aiUJ/nsOZ3GnK5ItmBnHirfAJ8DQDWJPf/GGgdgBndaJCpbCzWSvgmmJHvJNNLb3slzJD8y/js+UtXOyyfkjMFappI+N0sCejZDbsD82VRvHbUiAhoZxSMBl5bosUJTPDmP7y52hC9+BWPGGPd7LbrN43eW3tt3PaQ0eTGSRGRN+vLKPNpIWGwTRmLLDhur9sUD9OAe40r4aPUQ0Ny4/NU9HPxt0ODMCxRwCUXyxiNeoYdo5+4VtT+7M0xVWJCMG+KiVMpwtS+WBSnw="];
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
        netguard = {};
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
        # Free Play app for the install-triggered deferred ops test: its
        # battery policy and notification grant wait for Play to install it.
        ntfy.enable = true;
      };

      # The image only picks the assistant on a phone's first boot, so the
      # controller sets it.
      roles.assistant = "dev.bcnelson.oscar.assist";
    };
  };
}
