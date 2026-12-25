{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
# oscar-os (formerly graphene-nix): builds re-signed GrapheneOS OTAs (official release + our
# additions in `product`, signed with our avb/ota keys) whenever GrapheneOS
# ships a release, and serves them to the phones' Updater at
# https://ota.phone.bcnelson.dev/. Build and serve both live on romeo; the
# modules come from the oscar-os flake (README there has the full story).
#
# Keys: the four private ones are hand-imported agenix secrets
# (scripts/graphene-import-keys <dir>, then `just rekey`), rekeyed for romeo
# only; the module hands each to the service with LoadCredential, which
# systemd reads as root. The public certs are plain files in ./graphene-nix.
# avb_pkmd.bin there is not used on romeo (the builder derives it from
# avb.key); it is what spike/flash-initial.sh needs on the workstation.
#
# avb.key is the one key that matters: a phone locked with it accepts updates
# only signed by it, so losing it means wiping phones to move them. The master
# copy is the agenix store in this repo.
#
# Changing what goes into the image -- the URL, `probes`, the oscar-os
# scripts -- makes the next run respin the current release (N.1, N.2, ...), so
# phones get it without waiting for GrapheneOS. Moving the URL means keeping
# the old one serving until every phone has installed a release that points at
# the new one.
let
  dataDirs = config.data.dirs;
  host = "ota.phone.bcnelson.dev";
  installerHost = "install.phone.bcnelson.dev";
  attestationHost = "attest.phone.bcnelson.dev";
  secrets = config.age.secrets;
  cfg = config.services.oscar-os;
  oscarApks = "${inputs.oscar-os.packages.${pkgs.stdenv.hostPlatform.system}.oscar-system}";

  # One signing key per privileged app, each different from probe.pk8 and
  # from each other (the release fails otherwise): the controller's
  # certificate is what its SELinux domain and the root daemon trust, the
  # Auditor's is what paired phones and the attestation server pin, and
  # updates of the assistant/launcher must carry theirs to install over the
  # preinstalled copy. All four are long-lived like avb.key: replacing one
  # breaks whatever pinned it.
  #
  # Each feature below turns itself on once its key is in the repo -- the
  # master-encrypted secrets/graphene-nix/<app>_pk8.age and its certificate
  # graphene-nix/<app>.crt.pem -- so the config could land before the keys
  # did, and a missing key leaves that feature off instead of breaking
  # romeo's evaluation (and with it CI for every host). Flakes only see
  # tracked files: `git add` them, and `just rekey` before committing, as for
  # any new secret. Once all four exist this gate can go.
  appKeys = ["controller" "auditor" "assist" "launcher"];
  keyFile = app: ./secrets/graphene-nix + "/${app}_pk8.age";
  certFile = app: ./graphene-nix + "/${app}.crt.pem";
  secretName = app: "graphene-nix-${app}-pk8";
  hasKey = app: builtins.pathExists (keyFile app) && builtins.pathExists (certFile app);
  readyKeys = builtins.filter hasKey appKeys;
  ready = app: builtins.elem app readyKeys;
  # keys.<app> / keys.<app>Cert for the apps whose key exists
  appKeyOptions = lib.listToAttrs (lib.concatMap (app: [
      (lib.nameValuePair app secrets.${secretName app}.path)
      (lib.nameValuePair "${app}Cert" (certFile app))
    ])
    readyKeys);
in {
  imports = [inputs.oscar-os.nixosModules.default];

  age.secrets =
    {
      graphene-nix-avb-key.rekeyFile = ./secrets/graphene-nix/avb_key.age;
      graphene-nix-ota-key.rekeyFile = ./secrets/graphene-nix/ota_key.age;
      graphene-nix-probe-pk8.rekeyFile = ./secrets/graphene-nix/probe_pk8.age;
      graphene-nix-spike-pass.rekeyFile = ./secrets/graphene-nix/spike_pass.age;
      # Cloudflare DNS-01 token for the bcnelson.dev certs (see TLS below).
      cloudflare_dns_api_token.rekeyFile = ../../../secrets/store/cloudflare_dns_api_token.age;
    }
    // lib.listToAttrs (map (app: lib.nameValuePair (secretName app) {rekeyFile = keyFile app;}) readyKeys);

  services.oscar-os = {
    builder = {
      enable = true;
      devices = ["caiman"];
      # stable-security-preview is GrapheneOS's stable build plus embargoed
      # Android patches (build N+1), a separate build, so each GrapheneOS
      # release now costs two builds here. Phones ask for it only with the
      # Updater's "Receive security preview releases" on, so stable stays
      # published, and stays first: the first channel is the one that gets
      # install zips and that the web installer reads.
      channels = ["stable" "stable-security-preview"];
      # updaterUrl defaults to https://${host}/ from the server below.

      keys =
        {
          avb = secrets.graphene-nix-avb-key.path;
          ota = secrets.graphene-nix-ota-key.path;
          apk = secrets.graphene-nix-probe-pk8.path;
          passphrase = secrets.graphene-nix-spike-pass.path;
          otaCert = ./graphene-nix/ota.crt;
          apkCert = ./graphene-nix/probe.crt.pem;
        }
        // appKeyOptions;

      # No test app / settings overlay / permission grant on real phones.
      probes = false;

      # USB-C port fully on by default (GrapheneOS's default is data only
      # while unlocked), so the test caiman stays reachable over adb after
      # a remote reboot. Only a default: a value picked in Settings wins.
      # Drop this (back to GrapheneOS's default) before a daily-driver phone
      # runs these images; it weakens the locked-phone USB protection.
      usbPortMode = "on";

      # Declarative Android: the controller (priv-app), its root daemon oscard
      # and their SELinux policy, which must compile against each GrapheneOS
      # release or that release fails here (phones just stay on the previous
      # one). The profile owner and notification watcher come along by
      # default; the profile owner must keep its package and key once a work
      # profile exists. The hotword broker has no default: it gives apps
      # (with consent) the Pixel's always-on DSP wake word detector, which the
      # assistant below uses. Production mode and a locked bootloader required
      # (both defaults): the phone is a daily driver, not an emulator.
      controller = {
        enable = ready "controller";
        hotwordApk = "${oscarApks}/hotword.apk";
      };

      # Preinstalled in /product/app. The assistant is the default ASSISTANT
      # role holder only on a phone's first boot; on phones set up before
      # this, make it (and the launcher, which GrapheneOS has no default-home
      # setting for) the role holder through the controller config:
      # android.users.owner.roles.{assistant,home}.
      assist.enable = ready "assist";
      launcher.enable = ready "launcher";

      # Auditor patched to verify phones on our AVB key ("oscar-os, signed by
      # bcnelson") and to know the attestation server below. outDir also gets
      # auditor.apk and auditor-signer.sha256, which the server reads.
      auditor = {
        enable = ready "auditor";
        signer = "bcnelson";
      };

      # outDir only holds rebuildable output: losing it costs the next
      # release's incrementals (phones download the full OTA instead), so it
      # lives on replaceable storage. ~1.7 GB per kept full OTA per device.
      # The module makes the builder wait for its mount.
      outDir = "${dataDirs.level6}/graphene-nix/ota";
      # ~10 GB + ~5 GB per incremental while building, emptied afterwards. The
      # root NVMe; the default under /var/cache would be the same disk anyway.
      workDir = "${dataDirs.level7}/graphene-nix";
      deltas = 2;

      # Publish an install zip with each release for the web installer below:
      # ~2.2 GB download and a few minutes per release, ~2.5 GB in outDir
      # (current release only) and ~15 GB more in workDir while building.
      installImage.enable = true;
    };

    server = {
      enable = true;
      hostName = host;
    };

    # WebUSB installer that flashes the current release's install zip, for
    # first installs from stock Android. On its own name rather than under
    # ${host}/install/ so the OTA host stays phones-only; releasesUrl stays the
    # OTA server, and the module adds CORS for this origin on its channel
    # files and install zips.
    installer = {
      enable = true;
      hostName = installerHost;
      path = "/";
    };

    # Self-hosted AttestationServer for the Auditor: trusts this builder's AVB
    # key and Auditor signer by default (read from outDir, optional until the
    # first Auditor release exists). Phones pin this URL when they enroll, so
    # it has to stay put. No alert email for now (email = null).
    attestation = {
      enable = true;
      hostName = attestationHost;
      operator = "bcnelson";
      # The module defaults to [::1]:8080, which collides with
      # audiobookshelf's 127.0.0.1:8080: nginx resolves `localhost` to both
      # and round-robins, so half of audiobookshelf's requests landed here
      # (400 "Multiple Host headers"). 8089 is free on romeo.
      port = 8089;
    };
  };

  # The module's RequiresMountsFor on outDir orders against nothing here:
  # trove/replaceable is a ZFS-native mount, whose .mount unit systemd only
  # tracks passively. Without this, a build started at boot (buildOnChange)
  # can beat zfs-mount.service and write its release into the bare mountpoint
  # on the root disk, where it is then hidden under the dataset.
  systemd.services.oscar-builder = {
    requires = ["zfs-mount.service"];
    # romeo resolves through its local unbound, which can still be starting
    # when network-online.target is reached; a boot-time build then failed
    # with "Could not resolve host" (2026-12-08, twice). Order after it, and
    # retry in case it is still not answering.
    after = ["zfs-mount.service" "network-online.target" "unbound.service"];
    wants = ["network-online.target"];
    serviceConfig.Restart = "on-failure";
    serviceConfig.RestartSec = "5min";

    # Migration from graphene-nix (2026-11): the builder used to run as the
    # `graphene-nix` user, and the old releases in outDir (the delta sources)
    # still belong to that uid. The module's tmpfiles rule only re-owns the
    # top directories, so the new `oscar-os` user couldn't replace or prune
    # them. "+" runs this as root outside the unit's sandbox, and as
    # ExecStartPre it can't race the first build the way a tmpfiles Z rule
    # could. A no-op once everything is owned by oscar-os; drop it after romeo
    # has done a build as the new user.
    serviceConfig.ExecStartPre = let
      b = cfg.builder;
    in ["+${pkgs.coreutils}/bin/chown -R oscar-os:oscar-os ${b.outDir} ${b.workDir}"];

    # A deploy must not kill a build half-way: every oscar-os bump changes
    # this unit, and switch-to-configuration restarts an active unit that
    # changed, so a 25-minute build died 16 minutes in and started over
    # (2026-12-04 00:14). Left running, it finishes on the old builder; the
    # module's oscar-builder-trigger then finds it active (its `start` is a
    # no-op), so the new builder's respin waits for the hourly timer.
    restartIfChanged = false;

    # The build shares romeo's CPUs with oscar-os CI and auto-update, which
    # someone is waiting on; it has hours. Relative to nix-daemon and the
    # rest of system.slice (default 100). The module already sets Nice=10
    # and IOSchedulingClass=idle, but the I/O class (and IOWeight) do
    # nothing on the root NVMe: its scheduler is `none`.
    serviceConfig.CPUWeight = 20;
  };

  ##########################################################################
  # TLS / nginx
  #
  # bcnelson.dev is a Cloudflare zone, so this cert uses Cloudflare DNS-01
  # instead of romeo's Porkbun default. Same token file whiskey uses for
  # git.bcnelson.dev, rekeyed for romeo. dnsResolver comes from the host-wide
  # security.acme.defaults in ../default.nix, which every DNS-01 on romeo needs
  # in order to bypass the local unbound.
  ##########################################################################
  age-template.files."bcnelson-dev-cloudflare-acme-env" = {
    vars.token = config.age.secrets.cloudflare_dns_api_token.path;
    content = "CF_DNS_API_TOKEN=$token";
  };

  security.acme.certs = lib.genAttrs [host installerHost attestationHost] (_: {
    dnsProvider = "cloudflare";
    environmentFile = config.age-template.files."bcnelson-dev-cloudflare-acme-env".path;
  });

  services.nginx.virtualHosts = lib.genAttrs [host installerHost attestationHost] (_: {
    acmeRoot = null;
    http2 = true;
  });
}
