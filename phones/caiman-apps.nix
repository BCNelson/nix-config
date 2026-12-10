# caiman (test phone): every app of the daily-driver phone a store can install, to test
# declarative installs at scale. The signers come from oscar-os's signer database
# (modules/catalog/signers, scanned off that phone with `oscar-rebuild catalog signers add
# --adb`), so an app here is just its package name and launcher label.
#
# Play apps install through Aurora with its anonymous login (android.stores.play.via), with
# no Google account and no taps. The anonymous login can't buy apps, so the paid ones go
# through sandboxed Play and need an account that owns them.
#
# Left out: Google's system pieces (Play services, SafetyCore, Key Verifier, Pixel Camera,
# Connectivity and Support Services), apps with no public Play listing (Aletheia, Sacred
# Music, ZeroDay Locked), F-Droid and Obtainium themselves (installed with their apps), the
# pre-Oscar assistant (dev.bcnelson.assist; caiman runs dev.bcnelson.oscar.assist), and what
# no store installs (a patched YouTube, a debug build, two WebAPKs).
{
  lib,
  androidPkgs,
  ...
}: let
  # the daily phone's apps that the catalog has (bitwarden, tasker, ntfy and kvaesitso are
  # programs in caiman.nix)
  catalog = with androidPkgs; [
    autolocation
    autonotification
    autowear
    busy-bar
    davx5
    firefox
    gboard
    home-assistant
    immich
    kdeconnect
    keep
    pebble-core
    read-you
    signal
    syncthing-fork
    tasks
    wear-os
  ];

  # apps outside the catalog, by package name: launcher label
  play = {
    "ai.openclaw.app" = "OpenClaw Node";
    "ai.polycam" = "Polycam";
    "air.com.midjiwan.polytopia" = "Polytopia";
    "app.aawireless" = "AAWireless";
    "apps.syrupy.metadataviewer" = "Metadata Viewer";
    "ca.cgagnier.wlednativeandroid" = "WLED";
    "cloud.shelly.smartcontrol" = "Shelly Smart Control";
    "com.Wiggles3D.FiveMinuteDungeonTimer" = "5-Minute Dungeon";
    "com.alibaba.aliexpresshd" = "AliExpress";
    "com.alibaba.intl.android.apps.poseidon" = "Alibaba.com";
    "com.alltrails.alltrails" = "AllTrails";
    "com.ally.MobileBanking" = "Ally";
    "com.amazon.mShop.android.shopping" = "Amazon Shopping";
    "com.anthropic.claude" = "Claude";
    "com.atharok.barcodescanner" = "Barcode Scanner";
    "com.audible.application" = "Audible";
    "com.audiobookshelf.app" = "Audiobookshelf";
    "com.bah.r1smobile" = "Recreation.gov";
    "com.bambuna.podcastaddict" = "Podcast Addict";
    "com.beeper.android" = "Beeper";
    "com.brinker.chilis" = "Chili's";
    "com.brother.mfc.mobileconnect" = "Mobile Connect";
    "com.bshg.homeconnect.android.release.na" = "Home Connect";
    "com.ca.totaline" = "RC Mobile Tech";
    "com.chess" = "Chess";
    "com.chickfila.cfaflagship" = "Chick-fil-A";
    "com.collegehumor.chdropout" = "Dropout";
    "com.costco.app.android" = "Costco";
    "com.datadog.app" = "Datadog";
    "com.dd.doordash" = "DoorDash";
    "com.delta.mobile.android" = "Fly Delta";
    "com.digibites.accubattery" = "AccuBattery";
    "com.dingtai.snakecamera" = "OTG View2";
    "com.discord" = "Discord";
    "com.disney.disneyplus" = "Disney+";
    "com.dreame.smartlife" = "Dreamehome";
    "com.druk.servicebrowser" = "Service Browser";
    "com.dxlq.ibeacon" = "DX-SMART";
    "com.ebay.mobile" = "eBay";
    "com.ecobee.athenamobile" = "ecobee";
    "com.ecoflow" = "EcoFlow";
    "com.emn8.mobilem8.nativeapp.bk" = "Burger King";
    "com.facebook.orca" = "Messenger";
    "com.firststophealth" = "First Stop Health";
    "com.fitbit.FitbitMobile" = "Fitbit";
    "com.fiveguys.olo.android" = "FIVE GUYS";
    "com.flyersoft.moonreaderp" = "Moon+ Reader Pro";
    "com.geeksville.mesh" = "Meshtastic";
    "com.github.android" = "GitHub";
    "com.givebacks" = "Givebacks";
    "com.google.android.apps.bard" = "Gemini";
    "com.google.android.apps.chromecast.app" = "Google Home";
    "com.google.android.apps.docs" = "Drive";
    "com.google.android.apps.docs.editors.docs" = "Docs";
    "com.google.android.apps.docs.editors.slides" = "Slides";
    "com.google.android.apps.googleassistant" = "Assistant";
    "com.google.android.apps.googlevoice" = "Voice";
    "com.google.android.apps.kids.familylink" = "Family Link";
    "com.google.android.apps.maps" = "Maps";
    "com.google.android.apps.messaging" = "Messages";
    "com.google.android.apps.paidtasks" = "Google Opinion Rewards";
    "com.google.android.apps.photos" = "Photos";
    "com.google.android.apps.recorder" = "Recorder";
    "com.google.android.apps.subscriptions.red" = "Google One";
    "com.google.android.apps.tachyon" = "Meet";
    "com.google.android.apps.translate" = "Translate";
    "com.google.android.apps.walletnfcrel" = "Google Wallet";
    "com.google.android.apps.wearables.maestro.companion" = "Pixel Buds";
    "com.google.android.apps.youtube.music" = "YouTube Music";
    "com.google.android.calculator" = "Calculator";
    "com.google.android.calendar" = "Calendar";
    "com.google.android.contacts" = "Contacts";
    "com.google.android.deskclock" = "Clock";
    "com.google.android.dialer" = "Phone";
    "com.google.android.gm" = "Gmail";
    "com.google.android.stardroid" = "Sky Map";
    "com.google.android.youtube" = "YouTube";
    "com.google.ar.lens" = "Lens";
    "com.govee.home" = "Govee Home";
    "com.groundspeak.geocaching.intro" = "Geocaching";
    "com.groupme.android" = "GroupMe";
    "com.hulu.plus" = "Hulu";
    "com.ifactorconsulting.mobile.android.rockymountainpower" = "RMP";
    "com.ingka.ikea.app" = "IKEA";
    "com.joaomgcd.autoappshub" = "AutoApps";
    "com.joaomgcd.autoinput" = "AutoInput";
    "com.joaomgcd.autotools" = "AutoTools";
    "com.justwatch.justwatch" = "JustWatch";
    "com.keepa.mobile" = "Keepa";
    "com.keylesspalace.tusky" = "Tusky";
    "com.klutchcard.klutchapp" = "Klutch";
    "com.labnex.app.premium" = "LabNex";
    "com.lgeha.nuts" = "LG ThinQ";
    "com.linkedin.android" = "LinkedIn";
    "com.lumiunited.aqarahome.play" = "Aqara Home";
    "com.mcdonalds.app" = "McDonald's";
    "com.mcu.reolink" = "Reolink";
    "com.mixplorer.silver" = "MiXplorer";
    "com.mobidia.android.mdm" = "My Data Manager";
    "com.mobieos.karan.Wolf_Android14_11_13" = "One Night Ultimate Werewolf";
    "com.nextdoor" = "Nextdoor";
    "com.oceanwing.battery.cam" = "Anker eufy";
    "com.okta.android.auth" = "Okta Verify";
    "com.olo.dairyqueen.production" = "Dairy Queen";
    "com.onepassword.android" = "1Password";
    "com.openai.chatgpt" = "ChatGPT";
    "com.privacy.pay" = "Privacy";
    "com.privateinternetaccess.android" = "PIA VPN";
    "com.prusa3d.connect" = "Prusa";
    "com.rainbird" = "Rain Bird";
    "com.ramp.android.app" = "Ramp";
    "com.readermobile" = "Reader";
    "com.readwise" = "Readwise Highlights";
    "com.reddit.frontpage" = "Reddit";
    "com.redrazors.pathbuilder2e" = "Pathbuilder 2e";
    "com.roku.remote" = "Roku Remote";
    "com.rubenmayayo.lemmy" = "Boost";
    "com.server.auditor.ssh.client" = "Termius";
    "com.shopify.arrive" = "Shop";
    "com.Slack" = "Slack";
    "com.sofi.mobile" = "SoFi";
    "com.sony.songpal.mdr" = "Sound Connect";
    "com.sportclips.ultimatemvp" = "Sport Clips";
    "com.statefarm.pocketagent" = "State Farm";
    "com.tailscale.ipn" = "Tailscale";
    "com.td.thermcam" = "ThermCam";
    "com.termux" = "Termux";
    "com.thehomedepot" = "Home Depot";
    "com.todoist" = "Todoist";
    "com.tplink.iot" = "Tapo";
    "com.tplink.tpm5" = "Deco";
    "com.tuya.smartlife" = "SmartLife";
    "com.ubercab" = "Uber";
    "com.uhaul.android.myuhaul" = "U-Haul";
    "com.umitapp.multicounter" = "Multi Counter";
    "com.urbandroid.dontkillmyapp" = "DontKillMyApp";
    "com.valvesoftware.android.steam.community" = "Steam";
    "com.venmo" = "Venmo";
    "com.vidangel.thechosen" = "Angel";
    "com.wakdev.nfctools.pro" = "NFC Tools PRO";
    "com.walmart.android" = "Walmart";
    "com.wered.sensorsmultitool" = "Sensors Multitool";
    "com.wolfram.android.alphapro" = "WolframAlpha";
    "com.yotoplay.yoto" = "Yoto";
    "com.zillow.android.zillowmap" = "Zillow";
    "de.bluetrigger.tasmotrol" = "Tasmotrol";
    "de.westnordost.streetcomplete" = "StreetComplete";
    "dev.herdr.app" = "Herdr (Play)";
    "droso.application.nursing" = "Nursing";
    "im.vector.app" = "Element Classic";
    "io.element.android.x" = "Element X";
    "io.grus.app.smartcamera" = "Smart Endoscope";
    "md.obsidian" = "Obsidian";
    "moe.zhs.caffeine" = "Caffeine";
    "mtstylesforklwp.kustom.pack" = "MT Styles for Kustom KLWP";
    "net.techet.netanalyzer.an" = "Network Analyzer";
    "net.usb.usby4" = "USB endoscope camera";
    "no.nordicsemi.android.mcp" = "nRF Connect";
    "org.connectbot" = "ConnectBot";
    "org.consumerreports.ratings" = "CR";
    "org.familysearch.mobile" = "Family Tree";
    "org.intoorbit.spectrum" = "Spectroid";
    "org.jellyfin.mobile" = "Jellyfin";
    "org.kustom.wallpaper" = "Kustom LWP";
    "org.kustom.wallpaper.pro" = "KLWP Pro";
    "org.kustom.widget" = "Kustom Widget";
    "org.kustom.widget.pro" = "KWGT Pro";
    "org.lds.ldssa" = "Gospel Library";
    "org.lds.ldstools" = "Member Tools";
    "org.lds.liv" = "Gospel Living";
    "org.lds.stream" = "Gospel Stream";
    "org.prowl.torque" = "Torque Pro";
    "org.sclhealth.sclmychart" = "Intermountain Health";
    "org.selecthealth.myhealth" = "Select Health";
    "org.telegram.messenger" = "Telegram";
    "org.zwanoo.android.speedtest" = "Speedtest";
    "tv.standard.nebula" = "Nebula";
    "us.zoom.videomeetings" = "Zoom";
    "www.romateck.com.u1" = "SofaBaton";
  };

  # paid on Play: Aurora's anonymous login can't install them (DAVx5 too, below)
  paid = [
    "com.flyersoft.moonreaderp"
    "com.labnex.app.premium"
    "com.mixplorer.silver"
    "com.wakdev.nfctools.pro"
    "net.techet.netanalyzer.an"
    "org.kustom.wallpaper.pro"
    "org.kustom.widget.pro"
    "org.prowl.torque"
  ];

  # from their releases through Obtainium; each URL was checked against the signer the phone
  # has (`oscar-rebuild catalog signers add --from obtainium --url … --dry-run`)
  obtainium = {
    "app.morphe.manager" = {
      label = "Morphe";
      way.url = "https://github.com/MorpheApp/morphe-manager";
    };
    "app.revanced.android.gms" = {
      label = "MicroG RE";
      # Morphe's GmsCore fork (same package name as ReVanced's, another key); each release
      # has per-ABI and no-icon builds beside the universal one
      way = {
        url = "https://github.com/MorpheApp/MicroG-RE";
        settings.apkFilterRegEx = "^microg-[0-9.]+\\.apk$";
      };
    };
    "app.revanced.manager.flutter" = {
      label = "ReVanced Manager";
      way.url = "https://github.com/ReVanced/revanced-manager";
    };
    "com.ai.assistance.operit" = {
      label = "Operit AI";
      way.url = "https://github.com/AAswordman/Operit";
    };
    "com.akylas.documentscanner" = {
      label = "OSS Document Scanner";
      # the repository also releases Card Wallet, often as its latest release, so the
      # host can't resolve "latest": Obtainium installs it, picking the scanner's releases
      way = {
        url = "https://github.com/ossappscollective/OSS-DocumentScanner";
        settings = {
          # titles look like "OSS Document Scanner(android): v2.00.2 Build 168"
          filterReleaseTitlesByRegEx = "^OSS Document Scanner\\(android\\)";
          apkFilterRegEx = "arm64-v8a";
        };
      };
      method = "track";
    };
    "com.beemdevelopment.aegis" = {
      label = "Aegis";
      way.url = "https://github.com/beemdevelopment/Aegis";
    };
    "com.fredrikburmester.streamyfin" = {
      label = "Streamyfin";
      # phone and TV builds in each release
      way = {
        url = "https://github.com/streamyfin/streamyfin";
        settings.apkFilterRegEx = "phone";
      };
    };
    "com.superproductivity.superproductivity" = {
      label = "Super Productivity";
      way.url = "https://github.com/super-productivity/super-productivity";
    };
    "nriver.pocket.trilium" = {
      label = "Pocket Trilium";
      way.url = "https://github.com/Nriver/pocket-trilium";
    };
  };

  # F-Droid apps (none now: Shelter made its own work profile, and Android allows one per
  # device, which the declared `work` profile below takes)
  fdroid = {};

  # Where the apps above live, by package name; everything else is the owner's.
  #
  # Work profile (oscar-os's profile owner): Google Workspace under a work account, and the
  # meeting apps. Workspace apps stay in the owner too: one APK, installed for both users.
  workShared = [
    "com.google.android.gm"
    "com.google.android.calendar"
    "com.google.android.apps.docs"
    "com.google.android.apps.docs.editors.docs"
    "com.google.android.apps.docs.editors.slides"
    "com.google.android.apps.tachyon"
  ];
  workOnly = [
    "com.Slack"
    "us.zoom.videomeetings"
    "com.okta.android.auth"
    "com.datadog.app"
    "com.onepassword.android"
    "com.ramp.android.app"
  ];
  # Private Space: money, health and 2FA, locked on their own and hidden while locked
  privateOnly = [
    "com.ally.MobileBanking"
    "com.sofi.mobile"
    "com.venmo"
    "com.google.android.apps.walletnfcrel"
    "org.sclhealth.sclmychart"
    "org.selecthealth.myhealth"
    "com.firststophealth"
    "com.fitbit.FitbitMobile"
    "com.beemdevelopment.aegis"
  ];

  # an android.apps name per package: lower case, dashes (unique across this list; none
  # collides with a catalog name)
  nameOf = p: lib.concatStringsSep "-" (lib.filter (s: s != "") (lib.splitString "_" (builtins.replaceStrings ["."] ["_"] (lib.toLower p))));

  mk = package: args: lib.android.mkApp ({name = nameOf package;} // {inherit package;} // args);

  pkgs' =
    lib.mapAttrsToList (p: label:
      mk p {
        inherit label;
        defaultWay = "play";
        ways.play = {};
      })
    play
    ++ lib.mapAttrsToList (p: a:
      mk p {
        inherit (a) label;
        defaultWay = "obtainium";
        ways.obtainium = a.way;
      })
    obtainium
    ++ lib.mapAttrsToList (p: label:
      mk p {
        inherit label;
        defaultWay = "fdroid";
        ways.fdroid = {};
      })
    fdroid;
in {
  android = {
    stores.play.via = "aurora";

    apps =
      lib.genAttrs (map nameOf paid ++ ["davx5"]) (_: {store = "play";})
      // lib.mapAttrs' (p: a: lib.nameValuePair (nameOf p) {install.method = a.method;})
      (lib.filterAttrs (_: a: a ? method) obtainium);

    users = {
      owner.packages = catalog ++ lib.filter (p: !lib.elem p.pname (map nameOf (workOnly ++ privateOnly))) pkgs';

      # One per device. Google sign-in and the Workspace apps need sandboxed Play in the
      # profile itself (installed for it from the owner's APK).
      work = {
        type = "managedProfile";
        displayName = "Work";
        packages = lib.filter (p: lib.elem p.pname (map nameOf (workShared ++ workOnly))) pkgs';
        apps = {
          playServices = {};
          playStore = {};
        };
        profile = {
          organizationName = "Work";
          # work events in the personal calendar (Calendar supports connected apps)
          crossProfile.packages = ["com.google.android.calendar"];
          # caiman is the test phone: adb into the profile for debugging (a new work profile
          # forbids it)
          restrictions.no_debugging_features = false;
        };
      };

      # The owner's Private Space (no profile owner). Its apps get their store (Aurora,
      # Obtainium) installed in the space; Play services for push and the banks' checks.
      private = {
        type = "privateSpace";
        displayName = "Private";
        packages = lib.filter (p: lib.elem p.pname (map nameOf privateOnly)) pkgs';
        apps = {
          playServices = {};
          playStore = {};
        };
      };

      # For crossing borders: a full user with no accounts and no apps beyond the system's,
      # to switch to while the owner stays locked (its keys evicted after a reboot).
      travel.displayName = "Travel";
    };
  };
}
