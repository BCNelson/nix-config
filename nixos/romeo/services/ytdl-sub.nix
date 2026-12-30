{
  config,
  lib,
  pkgs,
  ...
}:
# YouTube channels as TV shows for Silo (./silo.nix, library "YouTube"),
# downloaded by ytdl-sub (nixpkgs' services.ytdl-sub). It replaces Tube
# Archivist (a docker-compose stack, removed 2026-12-20), whose ID-named files
# and Elasticsearch-only metadata no media server can read.
#
# Each channel is a show (`<show>/Season YYYY/sYYYY.eMMDDN - <title>.mp4`)
# with tvshow.nfo and episode NFOs, which Silo's nfo provider reads. Silo's
# tiers hide anything unrated, so every channel carries a content rating
# (written as <mpaa>): group channels under `"= <genre> | = <rating>"`.
# Channels with no advisory age are held by that rating alone, so TV-Y
# passes the Kids tier's PG cap.
#
# Adding a channel: add it under its rating below and push. ytdl-sub
# downloads the channel's whole back catalogue on the next run.
# That files videos under the year they were uploaded; a channel with real
# seasons goes in `seasonedShows` instead.
let
  inherit (config.nixarr) mediaDir;
  name = "youtube";
  unit = "ytdl-sub-${name}";
  cfg = config.services.ytdl-sub;
  instance = cfg.instances.${name};

  # Shows and the working directory share one parent, which is the unit's
  # only ReadWritePaths entry: each entry is its own bind mount, and a
  # rename across two of them is EXDEV, so ytdl-sub would copy every file
  # instead of moving it. (The module's default working directory is /run,
  # i.e. RAM.) Silo's library is showsDir alone.
  baseDir = "${mediaDir}/youtube-tv";
  showsDir = "${baseDir}/shows";
  workDir = "${baseDir}/.work";
  stateDir = "/var/lib/ytdl-sub/${name}";

  # Channel name (the show's folder) -> URL, grouped by genre and rating.
  channels = {
    "= Kids | = TV-Y" = {
      "Latter Day Kids" = "https://www.youtube.com/channel/UCqcV3DaWnvf2j-Dl1w7nNyA";
      "SciShow Kids" = "https://www.youtube.com/channel/UCRFIPG2u1DxKLNuE3y2SjHA";
    };
  };

  # Shows with real seasons, one YouTube playlist each. YouTube has no season
  # or episode metadata (yt-dlp's season_number is empty), so the numbers are
  # declared here and the episode number is the position in the playlist.
  #
  # A new season needs an entry here; new episodes of a listed season don't.
  # Only listed playlists are downloaded, which leaves out Jet Lag's trailers.
  #
  # Jet Lag's numbers are its own: the Nebula links in the video descriptions
  # say jetlag-s19e3. The two-part NYC game, between 13 and 14, has no number
  # there (Snake is s14), so it is season 0.
  seasonedShows = {
    "= Travel | = TV-PG" = {
      "Jet Lag: The Game" = {
        "0" = {
          name = "Specials";
          playlist = "PLB7ZcpBcwdC5aiPqLOh4v2mGGxm2_gmu6";
        };
        "1" = {
          name = "Connect Four Across America";
          playlist = "PLB7ZcpBcwdC7z1fCZetTI8TPeLlgagF9v";
        };
        "2" = {
          name = "Circumnavigation";
          playlist = "PLB7ZcpBcwdC7rGYl6StHarkLlgeZX66oL";
        };
        "3" = {
          name = "Tag Eur It";
          playlist = "PLB7ZcpBcwdC5B-l2FQNOPJVFpqF0QVxfG";
        };
        "4" = {
          name = "Battle 4 America";
          playlist = "PLB7ZcpBcwdC7ogXbMvwuBSfj3LHVRCqLc";
        };
        "5" = {
          name = "Race To The End Of The World";
          playlist = "PLB7ZcpBcwdC4SeH7qNw05wgU03HlRGiiS";
        };
        "6" = {
          name = "Capture The Flag Across Japan";
          playlist = "PLB7ZcpBcwdC6OjHpxnkSL2RzbmC2moNt1";
        };
        "7" = {
          name = "Tag Eur It 2";
          playlist = "PLB7ZcpBcwdC6wkQRczVE4Fz-4kUOIc3d1";
        };
        "8" = {
          name = "Arctic Escape";
          playlist = "PLB7ZcpBcwdC6zyXJyImHgVdrC4Vl8SNG9";
        };
        "9" = {
          name = "Hide + Seek";
          playlist = "PLB7ZcpBcwdC7gTO_IVdiBv8nVPLKbqNa4";
        };
        "10" = {
          name = "AU$TRALIA";
          playlist = "PLB7ZcpBcwdC4dhXkpNzUVsGFZp72v0UqL";
        };
        "11" = {
          name = "Tag Eur It 3";
          playlist = "PLB7ZcpBcwdC56V3DHxfFVTMDzera__IFi";
        };
        "12" = {
          name = "Hide + Seek: Japan";
          playlist = "PLB7ZcpBcwdC79KvPUh76PhFZ8x7q18hOW";
        };
        "13" = {
          name = "Schengen Showdown";
          playlist = "PLB7ZcpBcwdC64gYhvs3PyyM_fRKpjq1l0";
        };
        "14" = {
          name = "Snake";
          playlist = "PLB7ZcpBcwdC4ZwbTbCqICVjsZbgn80SaK";
        };
        "15" = {
          name = "Tag: All Stars";
          playlist = "PLB7ZcpBcwdC7X7UoXDLnT8pPbAH6a45jM";
        };
        "16" = {
          name = "Hide + Seek: UK";
          playlist = "PLB7ZcpBcwdC5V7encRbWQdst2keI78jyL";
        };
        "17" = {
          name = "Taiwan Rail Rush";
          playlist = "PLB7ZcpBcwdC7lbptiTx9d-eQLZuYvHeBm";
        };
        "18" = {
          name = "Stateside Scramble";
          playlist = "PLB7ZcpBcwdC4gFeZSxp55tgVXo4tJCsrv";
        };
        "19" = {
          name = "Japanorama";
          playlist = "PLKPpLfWggWh0";
        };
        "20" = {
          name = "Hide + Seek: Italy";
          playlist = "PLEwT9_lQOGB0";
        };
      };
    };
  };

  # "~" makes ytdl-sub read the value as override variables. Setting
  # episode_number here wins over the by-date numbering in __preset__.
  seasonedSubscription =
    show: seasons:
    lib.nameValuePair "~${show}" (
      {
        episode_number = "{playlist_index}";
        episode_number_padded = "{ %pad_zero( %int(episode_number), 2 ) }";
        # The preset puts the upload date in front.
        episode_title = "{title}";
      }
      // lib.concatMapAttrs (
        number: season:
        let
          prefix = "s${lib.fixedWidthString 2 "0" number}";
        in
        {
          "${prefix}_name" = season.name;
          "${prefix}_url" = "https://www.youtube.com/playlist?list=${season.playlist}";
        }
      ) seasons
    );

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
  # The import takes several runs if YouTube rate-limits it (the first try,
  # at 0.75 s between requests, was cut off after ~200 videos), so each
  # import run seeds only the videos not yet in a show's download archive,
  # lists the whole channel (break_on_existing off: the newest videos are
  # already archived after the first run) and counts the seeds left over.
  # Import ends -- ${importedMarker} is written and the unit runs plain
  # ytdl-sub -- when none are left, or after ${toString maxStalls} runs in a row that
  # imported nothing (videos since removed from YouTube never import; their
  # files stay in ${tubeArchivistDir} until that folder is removed by hand).
  # A video the import never reaches is not downloaded again later either:
  # normal runs stop at the newest archived video.
  #
  # Delete the marker (and ${stateDir}/import-*) to import again, e.g.
  # after adding a channel Tube Archivist had.
  ##########################################################################
  tubeArchivistDir = "${mediaDir}/youtube";
  importFrom = {
    "Latter Day Kids" = "UCqcV3DaWnvf2j-Dl1w7nNyA";
    "SciShow Kids" = "UCRFIPG2u1DxKLNuE3y2SjHA";
  };
  importedMarker = "${stateDir}/tubearchivist-imported";
  maxStalls = 3;
  archiveOf = show: "${showsDir}/${show}/.ytdl-sub-${show}-download-archive.json";

  yaml = pkgs.formats.yaml { };
  configFile = yaml.generate "config.yaml" instance.config;
  subscriptionsFile = yaml.generate "subscriptions.yaml" instance.subscriptions;
  importSubscriptionsFile = yaml.generate "subscriptions-import.yaml" (
    lib.recursiveUpdate instance.subscriptions {
      __preset__.ytdl_options.break_on_existing = false;
    }
  );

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

  # As root (protected_hardlinks keeps ytdl-sub from linking root's files),
  # outside the main unit's sandbox (see ${unit}-seed below): hardlink the
  # old files not yet imported into each subscription's working directory.
  seed = pkgs.writeShellScript "${unit}-seed" ''
    set -eu
    [ -e ${importedMarker} ] && exit 0
    # The timer starting ${unit} while it is already running is a no-op for
    # ${unit} but still starts this unit (Requires=), and reseeding wipes the
    # metadata the running import has fetched so far. (It did, at 00:00 on
    # 2026-12-19: four hours of Latter Day Kids metadata.)
    if ${config.systemd.package}/bin/systemctl is-active --quiet ${unit}.service; then
      echo "${unit} is running; not reseeding"
      exit 0
    fi
    ${lib.concatStrings (
      lib.mapAttrsToList (show: channelId: ''
        src=${lib.escapeShellArg "${tubeArchivistDir}/${channelId}"}
        dst=${lib.escapeShellArg "${workDir}/${show}"}
        archive=${lib.escapeShellArg (archiveOf show)}
        rm -rf "$dst"
        if [ -d "$src" ]; then
          install -d -o ${cfg.user} -g ${cfg.group} "$dst"
          done_ids=$(mktemp)
          if [ -e "$archive" ]; then ${lib.getExe pkgs.jq} -r 'keys[]' "$archive" > "$done_ids"; fi
          for f in "$src"/*.mp4; do
            [ -e "$f" ] || continue
            id=$(basename "$f" .mp4)
            grep -qxF -- "$id" "$done_ids" || ln -t "$dst" -- "$f"
          done
          rm -f "$done_ids"
          echo "seeded $(find "$dst" -name '*.mp4' | wc -l) videos for ${show} ($(find "$src" -maxdepth 1 -name '*.mp4' | wc -l) in Tube Archivist)"
        fi
      '') importFrom
    )}
  '';

  seedDirs = lib.concatMapStringsSep " " (show: lib.escapeShellArg "${workDir}/${show}") (
    lib.attrNames importFrom
  );
  run = pkgs.writeShellScript unit ''
    set -eu
    if [ ! -e ${importedMarker} ]; then
      rc=0
      ${importer}/bin/ytdl-sub-import --config ${configFile} sub ${importSubscriptionsFile} || rc=$?
      # Seeds yt-dlp used were moved into the shows; the rest are left.
      left=$(find ${seedDirs} -name '*.mp4' 2>/dev/null | wc -l)
      prev=$(cat ${stateDir}/import-left 2>/dev/null || echo -1)
      stalls=$(cat ${stateDir}/import-stalls 2>/dev/null || echo 0)
      if [ "$left" = "$prev" ]; then stalls=$((stalls + 1)); else stalls=0; fi
      echo "$left" > ${stateDir}/import-left
      echo "$stalls" > ${stateDir}/import-stalls
      echo "import: $left seeded videos not imported yet ($stalls runs in a row without progress)"
      if [ "$left" -eq 0 ] || [ "$stalls" -ge ${toString maxStalls} ]; then
        echo "import: done"
        touch ${importedMarker}
        rm -rf ${seedDirs}
      fi
      exit "$rc"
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
      readWritePaths = [ baseDir ];
      config.configuration.working_directory = lib.mkForce workDir;
      subscriptions = {
        __preset__ = {
          overrides = {
            tv_show_directory = showsDir;
            # Episode = MMDD then the day's upload count, one digit:
            # s2016.e01161 is the first video of Jan 16. The preset's MMDDNN
            # is six digits, and Silo takes at most five as an episode
            # number (internal/naming: maxEpisodeNumberDigits), so it made
            # no episodes at all. A 10th upload on one day carries into the
            # next day's number with a final 0, which no real upload has.
            episode_number = "{ %add( %mul( %int( %concat(upload_month, upload_day_padded) ), 10 ), upload_date_index ) }";
            episode_number_padded = "{ %pad_zero( %int(episode_number), 5 ) }";
          };
          # The Jellyfin preset leaves the container to yt-dlp (often
          # webm). mp4 is what the imported files are, and what yt-dlp
          # must expect for the import to match them.
          ytdl_options = {
            merge_output_format = "mp4";
            # $HOME is /var/empty.
            cachedir = "${stateDir}/yt-dlp-cache";
          };
          # YouTube rate-limited the import at the preset's 0.75 s between
          # requests (~6 requests a video, ~300 videos an hour). yt-dlp's
          # sleep_interval_requests takes one value, the max: 4 s, ~150
          # videos an hour. Normal runs only fetch a channel's new videos.
          throttle_protection.sleep_per_request_s = {
            min = 2.0;
            max = 4.0;
          };
        };
        "Jellyfin TV Show by Date" = channels;
        # 1080p: these are hour-long 4K60 videos, ~10 GB each at the default
        # best quality (over 1 TB for Jet Lag) against ~2 GB.
        "Jellyfin TV Show Collection | Max 1080p" = lib.mapAttrs (_: lib.mapAttrs' seasonedSubscription) seasonedShows;
      };
    };
  };

  systemd.tmpfiles.rules = [
    "d ${baseDir}  2775 ${cfg.user} ${cfg.group} - -"
    "d ${showsDir} 2775 ${cfg.user} ${cfg.group} - -"
    "d ${workDir}  0750 ${cfg.user} ${cfg.group} - -"
  ];

  systemd.services.${unit} = {
    # An import run takes hours; a deploy must not kill it halfway (the next
    # run picks up the new configuration).
    restartIfChanged = false;
    # Required, so a failed seed stops the run instead of letting it
    # download every imported video again.
    requires = [ "${unit}-seed.service" ];
    after = [ "${unit}-seed.service" ];
    unitConfig.RequiresMountsFor = [ baseDir ];
    serviceConfig.ExecStart = lib.mkForce run;
  };

  # Its own unit, not a `+` ExecStartPre: that still runs in the main unit's
  # mount namespace, where ReadWritePaths makes workDir a separate bind
  # mount, and ln across mounts fails with EXDEV even on one dataset.
  systemd.services."${unit}-seed" = {
    description = "Seed ytdl-sub's working directory with Tube Archivist's files";
    unitConfig.RequiresMountsFor = [
      tubeArchivistDir
      workDir
    ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = seed;
    };
  };
}
