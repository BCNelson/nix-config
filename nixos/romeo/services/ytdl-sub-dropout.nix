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

  # Genre and rating -> show -> its page (watch.dropout.tv/<slug>) and artwork
  # (the page's og:image). Seasons aren't listed: every run looks up which ones
  # there are, so new ones come by themselves.
  shows = {
    # Silo's Adults tier only.
    "= Comedy | = TV-MA" = {
      "Game Changer" = {
        slug = "game-changer";
        plot = "The game show where there's a new, surprise premise every episode.";
        art = "03ef381c-3292-4cd1-98df-b089ec6c265e";
      };
      "Make Some Noise" = {
        slug = "make-some-noise";
        plot = "A game show where talented contestants compete to bring to life silly prompts.";
        art = "93cf8fba-8364-4048-bf67-1d0c737f1f2d";
      };
    };
  };

  # "~" makes ytdl-sub read the value as override variables. The script turns
  # dropout_slug into the seasons.
  subscription =
    show:
    { slug, plot, ... }:
    lib.nameValuePair "~${show}" {
      dropout_slug = slug;
      tv_show_plot = plot;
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

  systemd.tmpfiles.rules = [ "d ${workDir} 0750 ${cfg.user} ${cfg.group} - -" ];

  systemd.services.${unit} = {
    # A first run takes hours; a deploy must not kill it halfway.
    restartIfChanged = false;
    unitConfig.RequiresMountsFor = [ baseDir ];
    serviceConfig = {
      LoadCredential = [ "login:${config.age.secrets.dropout-login.path}" ];
      ExecStartPre = "${lib.getExe prepare} \${CREDENTIALS_DIRECTORY}/login ${cookieFile} ${subscriptionsTemplate} ${subscriptionsFile}";
      # The module's command, with the seasons filled in.
      ExecStart = lib.mkForce "${lib.getExe cfg.package} --config ${configFile} sub ${subscriptionsFile}";
      ExecStopPost = finish;
    };
  };
}
