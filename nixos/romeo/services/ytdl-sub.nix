{
  config,
  lib,
  pkgs,
  ...
}:
# YouTube channels as TV shows for Silo (./silo.nix, library "YouTube"),
# downloaded by ytdl-sub (nixpkgs' services.ytdl-sub). It replaces Tube
# Archivist (../docker-services/defs/tubearchivist.nix), whose ID-named files
# and Elasticsearch-only metadata no media server can read.
#
# Each channel is a show (`<show>/Season YYYY/sYYYY.eMMDDNN - <title>.mp4`)
# with tvshow.nfo and episode NFOs, which Silo's nfo provider reads. Silo's
# tiers hide anything unrated, so every channel carries a content rating
# (written as <mpaa>): group channels under `"= <genre> | = <rating>"`.
# Channels with no advisory age are held by that rating alone, so TV-Y
# passes the Kids tier's PG cap.
#
# Adding a channel: add it under its rating below and push. ytdl-sub
# downloads the channel's whole back catalogue on the next run.
let
  inherit (config.nixarr) mediaDir;
  name = "youtube";
  unit = "ytdl-sub-${name}";
  cfg = config.services.ytdl-sub;
  instance = cfg.instances.${name};

  showsDir = "${mediaDir}/youtube-tv";
  # On the same dataset as showsDir, so finished files are renamed into
  # place rather than copied. The module's default is /run (RAM).
  workDir = "${mediaDir}/.ytdl-sub-work";
  stateDir = "/var/lib/ytdl-sub/${name}";

  # Channel name (the show's folder) -> URL, grouped by genre and rating.
  channels = {
    "= Kids | = TV-Y" = {
      "Latter Day Kids" = "https://www.youtube.com/channel/UCqcV3DaWnvf2j-Dl1w7nNyA";
      "SciShow Kids" = "https://www.youtube.com/channel/UCRFIPG2u1DxKLNuE3y2SjHA";
    };
  };

  ##########################################################################
  # One-time import of Tube Archivist's downloads, so they aren't fetched
  # again. Tube Archivist kept them as ${tubeArchivistDir}/<channel id>/
  # <video id>.mp4, which is exactly what ytdl-sub's yt-dlp writes in its
  # working directory (`<working_directory>/<subscription>/%(id)S.%(ext)s`).
  # yt-dlp skips a video whose file is already there ("has already been
  # downloaded") and ytdl-sub carries on: metadata, thumbnail, NFOs, the
  # rename into the show and the download archive. Only the metadata comes
  # from YouTube.
  #
  # ytdl-sub empties its working directory before each subscription, so the
  # import run uses a copy of the launcher with that disabled. Tested on one
  # SciShow Kids video before this went in: no media request, the file kept
  # (remuxed locally to add chapters), TV-Y in both NFOs.
  #
  # Once ${importedMarker} exists the unit runs plain ytdl-sub. Delete the
  # marker to import again (e.g. after adding a channel Tube Archivist had).
  # Videos since removed from YouTube are not imported; their files stay in
  # ${tubeArchivistDir} until that folder is removed by hand.
  ##########################################################################
  tubeArchivistDir = "${mediaDir}/youtube";
  importFrom = {
    "Latter Day Kids" = "UCqcV3DaWnvf2j-Dl1w7nNyA";
    "SciShow Kids" = "UCRFIPG2u1DxKLNuE3y2SjHA";
  };
  importedMarker = "${stateDir}/tubearchivist-imported";

  yaml = pkgs.formats.yaml { };
  configFile = yaml.generate "config.yaml" instance.config;
  subscriptionsFile = yaml.generate "subscriptions.yaml" instance.subscriptions;

  # ytdl-sub with SubscriptionDownload._delete_working_directory a no-op.
  # The build fails if upstream renames the method or the wrapper changes
  # shape, rather than quietly importing nothing.
  importer = pkgs.runCommand "ytdl-sub-import" { } ''
    pkg=${cfg.package}
    grep -q 'def _delete_working_directory' \
      $pkg/lib/python*/site-packages/ytdl_sub/subscriptions/subscription_download.py
    mkdir -p $out/bin
    sed 's|^from ytdl_sub.main import main$|import ytdl_sub.subscriptions.subscription_download as _sd\n_sd.SubscriptionDownload._delete_working_directory = lambda self, is_error=False: None\nfrom ytdl_sub.main import main|' \
      $pkg/bin/.ytdl-sub-wrapped > $out/bin/.ytdl-sub-import-wrapped
    grep -q '_delete_working_directory = lambda' $out/bin/.ytdl-sub-import-wrapped
    sed "s|$pkg/bin/.ytdl-sub-wrapped|$out/bin/.ytdl-sub-import-wrapped|" \
      $pkg/bin/ytdl-sub > $out/bin/ytdl-sub-import
    grep -q "$out/bin/.ytdl-sub-import-wrapped" $out/bin/ytdl-sub-import
    chmod +x $out/bin/ytdl-sub-import $out/bin/.ytdl-sub-import-wrapped
  '';

  # As root (protected_hardlinks keeps ytdl-sub from linking root's files):
  # hardlink the old files into each subscription's working directory.
  seed = pkgs.writeShellScript "${unit}-seed" ''
    set -eu
    [ -e ${importedMarker} ] && exit 0
    ${lib.concatStrings (
      lib.mapAttrsToList (show: channelId: ''
        src=${lib.escapeShellArg "${tubeArchivistDir}/${channelId}"}
        dst=${lib.escapeShellArg "${workDir}/${show}"}
        rm -rf "$dst"
        if [ -d "$src" ]; then
          install -d -o ${cfg.user} -g ${cfg.group} "$dst"
          find "$src" -maxdepth 1 -name '*.mp4' -exec ln -t "$dst" {} +
          echo "seeded $(find "$dst" -name '*.mp4' | wc -l) videos for ${show}"
        fi
      '') importFrom
    )}
  '';

  run = pkgs.writeShellScript unit ''
    set -eu
    if [ ! -e ${importedMarker} ]; then
      ${importer}/bin/ytdl-sub-import --config ${configFile} sub ${subscriptionsFile}
      touch ${importedMarker}
      rm -rf ${lib.concatMapStringsSep " " (show: lib.escapeShellArg "${workDir}/${show}") (
        lib.attrNames importFrom
      )}
    else
      exec ${lib.getExe cfg.package} --config ${configFile} sub ${subscriptionsFile}
    fi
  '';
in
{
  services.ytdl-sub = {
    # Silo reads the library through the media group.
    group = "media";
    instances.${name} = {
      enable = true;
      schedule = "0/6:00";
      readWritePaths = [
        showsDir
        workDir
      ];
      config.configuration.working_directory = lib.mkForce workDir;
      subscriptions = {
        __preset__ = {
          overrides.tv_show_directory = showsDir;
          # The Jellyfin preset leaves the container to yt-dlp (often
          # webm). mp4 is what the imported files are, and what yt-dlp
          # must expect for the import to match them.
          ytdl_options.merge_output_format = "mp4";
        };
        "Jellyfin TV Show by Date" = channels;
      };
    };
  };

  systemd.tmpfiles.rules = [
    "d ${showsDir} 2775 ${cfg.user} ${cfg.group} - -"
    "d ${workDir}  0750 ${cfg.user} ${cfg.group} - -"
  ];

  systemd.services.${unit} = {
    unitConfig.RequiresMountsFor = [
      showsDir
      workDir
    ];
    serviceConfig = {
      ExecStartPre = [ "+${seed}" ];
      ExecStart = lib.mkForce run;
    };
  };
}
