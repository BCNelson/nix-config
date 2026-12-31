{
  config,
  lib,
  pkgs,
  ...
}:
# Dropout shows for Silo, downloaded by a third ytdl-sub instance into the same
# shows folder and Silo library as ./ytdl-sub.nix and ./ytdl-sub-nebula.nix.
# Its own unit, so a failed Dropout login can't fail the others.
#
# Login: the secret holds the account's email address on its first line and the
# password on its second. ./ytdl-sub-dropout-prepare.py signs in when the last
# session no longer works, and fails the unit (SystemdUnitFailed reports it)
# when it can't; ytdl-sub itself ignores login errors and exits 0.
#
# After each run ytdl-sub-dropout-av1 re-encodes new episodes to AV1 and replaces the
# downloads with the result.
let
  inherit (config.nixarr) mediaDir;
  name = "dropout";
  unit = "ytdl-sub-${name}";
  cfg = config.services.ytdl-sub;

  # As in ./ytdl-sub.nix: shows and working directory on one bind mount, so
  # finished videos are renamed into place rather than copied.
  baseDir = "${mediaDir}/youtube-tv";
  showsDir = "${baseDir}/shows";
  workDir = "${baseDir}/.work-${name}";
  # Kept between runs, so most runs don't sign in.
  cookieFile = "/var/lib/ytdl-sub/${name}/cookies.txt";

  # Genre and rating -> show -> its page (watch.dropout.tv/<slug>), artwork
  # (the page's og:image) and TMDB id. TMDB numbers the episodes as Dropout
  # does; with its id Silo also knows the ones still to come. Without, its
  # calendar calls the latest episode the season's finale. Seasons aren't listed: every run looks up which ones
  # there are, so new ones come by themselves.
  shows = {
    # Silo's Adults tier only.
    "= Comedy | = TV-MA" = {
      "Game Changer" = {
        slug = "game-changer";
        tmdb = "129412";
        plot = "The game show where there's a new, surprise premise every episode.";
        art = "03ef381c-3292-4cd1-98df-b089ec6c265e";
      };
      "Make Some Noise" = {
        slug = "make-some-noise";
        tmdb = "204031";
        plot = "A game show where talented contestants compete to bring to life silly prompts.";
        art = "93cf8fba-8364-4048-bf67-1d0c737f1f2d";
      };
    };
  };

  # "~" makes ytdl-sub read the value as override variables. The script turns
  # dropout_slug into the seasons.
  subscription =
    show:
    {
      slug,
      plot,
      tmdb,
      ...
    }:
    lib.nameValuePair "~${show}" {
      dropout_slug = slug;
      tv_show_plot = plot;
      tv_show_tmdb_id = tmdb;
    };

  yaml = pkgs.formats.yaml { };
  configFile = yaml.generate "config.yaml" cfg.instances.${name}.config;
  subscriptionsTemplate = pkgs.writeText "${unit}-subscriptions.json" (
    builtins.toJSON cfg.instances.${name}.subscriptions
  );
  subscriptionsFile = "/run/ytdl-sub/${name}/subscriptions.yaml";

  prepare = pkgs.writers.writePython3Bin "${unit}-prepare" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./ytdl-sub-dropout-prepare.py
  );

  # After every run, also a failed one: the shows' artwork, which yt-dlp
  # doesn't get (Dropout's image server does the cropping; the logo is in the
  # middle), and no info.json files, whose media URLs carry access tokens. The
  # TV presets always write those, and nothing here reads them.
  finish = pkgs.writeShellScript "${unit}-finish" ''
    set -eu
    get() {
      [ -e "$1" ] && return
      if ${lib.getExe pkgs.curl} -sS --fail --retry 3 --max-time 60 -o "$1.part" "$2"; then
        mv "$1.part" "$1"
      else
        rm -f "$1.part"
      fi
    }
    ${lib.concatStrings (
      lib.mapAttrsToList (show: { art, ... }: ''
        dir=${lib.escapeShellArg "${showsDir}/${show}"}
        if [ -d "$dir" ]; then
          art=https://vhx.imgix.net/chuncensoredstaging/assets/${art}.jpg
          get "$dir/poster.jpg" "$art?fit=crop&w=1000&h=1500&fm=jpg&q=90"
          get "$dir/fanart.jpg" "$art?w=1920&fm=jpg&q=90"
          # Silo prefers these to ytdl-sub's seasonNN-poster.jpg, a still of
          # the season's latest episode.
          for season in "$dir"/Season*/; do
            [ -d "$season" ] && [ -e "$dir/poster.jpg" ] || continue
            [ -e "$season/poster.jpg" ] || cp "$dir/poster.jpg" "$season/poster.jpg"
          done
          ${lib.getExe pkgs.findutils} "$dir" -name '*.info.json' -delete
        fi
      '') (lib.mergeAttrsList (lib.attrValues shows))
    )}
  '';

  # On the ytdl-sub units' one bind mount (see baseDir), so the finished file
  # is renamed over the original. Not workDir: ytdl-sub empties that.
  av1Dir = "${baseDir}/.work-${name}-av1";
  # The Arc A380, which Silo transcodes on too.
  gpu = "/dev/dri/by-driver/i915-render";

  # Dropout's H.264 (4-5 Mbit/s) to 10-bit AV1 of the same resolution, at
  # about 40% of the size. Which files are left to do is read from the files.
  # ytdl-sub goes by its download archive and the file names, so it doesn't
  # notice. global_quality runs from 1 (best) to 255; measured on Game Changer
  # (VMAF): 90 gives 97.6, 110 gives 95.9 on an easy minute but 91-95 across a
  # whole episode, 130 gives 93.3.
  av1 = pkgs.writeShellApplication {
    name = "${unit}-av1";
    runtimeInputs = [
      pkgs.ffmpeg
      pkgs.findutils
      pkgs.jq
    ];
    text = ''
      new=${av1Dir}/new.mp4
      failed=0

      # Codec, audio streams, video frames and whole seconds of a file.
      probe() {
        ffprobe -v error -count_packets \
          -show_entries stream=codec_type,codec_name,nb_read_packets:format=duration -of json "$1"
      }

      encode() {
        ffmpeg -nostdin -v error -y \
          -init_hw_device vaapi=va:${gpu} -hwaccel vaapi -hwaccel_output_format vaapi \
          -i "$1" -map 0:v:0 -map 0:a -map 0:s? -map_metadata 0 -map_chapters 0 \
          -vf scale_vaapi=format=p010 -c:v av1_vaapi -rc_mode CQP -global_quality 90 -g 240 \
          -c:a copy -c:s copy -movflags +faststart+use_metadata_tags "$new"
      }

      # The original is deleted, so be sure of the new file: nothing missing,
      # and every frame decodes.
      check() {
        jq -en --argjson old "$2" --argjson new "$(probe "$new")" '
          def video: [.streams[] | select(.codec_type == "video")][0];
          def audio: [.streams[] | select(.codec_type == "audio") | .nb_read_packets];
          ($new | video.codec_name) == "av1"
          and ($new | video.nb_read_packets) == ($old | video.nb_read_packets)
          and ($new | audio) == ($old | audio)
          and (($new.format.duration | tonumber) - ($old.format.duration | tonumber) | fabs) < 1
        ' > /dev/null \
          && ffmpeg -nostdin -v error -xerror -hwaccel vaapi -hwaccel_device ${gpu} \
            -i "$new" -map 0:v -map 0:a -f null -
      }

      while IFS= read -r -d "" file; do
        rm -f "$new"
        codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$file") || codec=unreadable
        [ "$codec" != av1 ] || continue
        if ! { old=$(probe "$file") && encode "$file" && check "$file" "$old"; }; then
          echo "FAILED, original kept: $file" >&2
          failed=1
          continue
        fi
        before=$(stat -c %s "$file")
        after=$(stat -c %s "$new")
        if [ "$after" -ge "$before" ]; then
          echo "not smaller, original kept: $file"
          continue
        fi
        touch -r "$file" "$new"
        chmod --reference="$file" "$new"
        # Flushed first, or a power cut could leave neither file.
        sync "$new"
        mv -f "$new" "$file"
        echo "$((before / 1000000)) MB -> $((after / 1000000)) MB: $file"
      done < <(find ${
        lib.escapeShellArgs (
          map (show: "${showsDir}/${show}") (lib.concatMap lib.attrNames (lib.attrValues shows))
        )
      } -name "*.mp4" -print0 2>/dev/null | sort -z)
      rm -f "$new"
      exit "$failed"
    '';
  };
in
{
  # Hand-entered; see the top of this file.
  age.secrets.dropout-login.rekeyFile = ../../../secrets/store/romeo/dropout_login.age;

  services.ytdl-sub.instances.${name} = {
    enable = true;
    # Once a day: a run opens the page of every video of every season, at the
    # pace below. Episodes come out weekly at most.
    schedule = "4:30";
    readWritePaths = [ baseDir ];
    config.configuration.working_directory = lib.mkForce workDir;
    subscriptions = {
      __preset__ = {
        overrides = {
          tv_show_directory = showsDir;
          # Dropout's own numbers.
          episode_number = ''{ %map_get( entry_metadata, "episode_number" ) }'';
          episode_number_padded = "{ %pad_zero( %int(episode_number), 2 ) }";
          # The preset puts the upload date in front, and the page's address
          # before the description. Dropout has no upload dates.
          episode_title = "{title}";
          episode_plot = "{description}";
          episode_date_standardized = "{release_date_standardized}";
          # The oldest episodes have no release date either; ytdl-sub would
          # say they came out today.
          episode_aired = ''{ %if( %bool( %map_get_non_empty( entry_metadata, "release_date", "" ) ), episode_date_standardized, "" ) }'';
          episode_year = "{ %slice( episode_aired, 0, 4 ) }";
        };
        nfo_tags.tags.aired = "{episode_aired}";
        video_tags.date = "{episode_aired}";
        # Season pages mix in behind-the-scenes videos, extended cuts of
        # sketches and downloads. The list doesn't number those, but their own
        # pages do, with numbers that episodes have too, so only the titles
        # tell them apart. ("Cut For Time" is a numbered episode.)
        match_filters.filters = [
          "episode_number & title!~='(?i)^behind the scenes|(extended cut|trailer)\\)?$'"
        ];
        output_directory_nfo_tags.tags = {
          plot = "{tv_show_plot}";
          studio = "Dropout";
          uniqueid = {
            attributes = {
              type = "tmdb";
              default = "true";
            };
            tag = "{tv_show_tmdb_id}";
          };
        };
        ytdl_options = {
          cookiefile = cookieFile;
          merge_output_format = "mp4";
          # $HOME is /var/empty.
          cachedir = "/var/lib/ytdl-sub/${name}/yt-dlp-cache";
          # Season pages run oldest first, so stopping at the first video we
          # have (the preset's default) would never reach a new episode.
          break_on_existing = false;
        };
        # Dropout answers 429 to a few dozen requests in quick succession.
        throttle_protection.sleep_per_request_s = {
          min = 2.0;
          max = 4.0;
        };
      };
      "Jellyfin TV Show Collection | Max 1080p" = lib.mapAttrs (_: lib.mapAttrs' subscription) shows;
    };
  };

  systemd.tmpfiles.rules = map (dir: "d ${dir} 0750 ${cfg.user} ${cfg.group} - -") [
    workDir
    av1Dir
  ];

  systemd.services.${unit} = {
    # A first run takes hours; a deploy must not kill it halfway.
    restartIfChanged = false;
    # Also after a failed run, which may have downloaded something.
    onSuccess = [ "${unit}-av1.service" ];
    onFailure = [ "${unit}-av1.service" ];
    unitConfig.RequiresMountsFor = [ baseDir ];
    serviceConfig = {
      LoadCredential = [ "login:${config.age.secrets.dropout-login.path}" ];
      ExecStartPre = "${lib.getExe prepare} \${CREDENTIALS_DIRECTORY}/login ${cookieFile} ${subscriptionsTemplate} ${subscriptionsFile}";
      # The module's command, with the seasons filled in.
      ExecStart = lib.mkForce "${lib.getExe cfg.package} --config ${configFile} sub ${subscriptionsFile}";
      ExecStopPost = finish;
    };
  };

  systemd.services."${unit}-av1" = {
    description = "Re-encode Dropout episodes to AV1";
    restartIfChanged = false;
    unitConfig.RequiresMountsFor = [ baseDir ];
    environment = {
      LIBVA_DRIVERS_PATH = "/run/opengl-driver/lib/dri";
      LIBVA_DRIVER_NAME = "iHD";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe av1;
      User = cfg.user;
      Group = cfg.group;
      SupplementaryGroups = [ "render" ];
      Nice = 15;
      IOSchedulingClass = "idle";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
      ReadWritePaths = [ baseDir ];
    };
  };
}
