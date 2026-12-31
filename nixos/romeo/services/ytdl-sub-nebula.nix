{
  config,
  lib,
  pkgs,
  ...
}:
# Nebula shows for Silo, downloaded by a second ytdl-sub instance into the same
# shows folder and Silo library as ./ytdl-sub.nix. Its own unit, so an expired
# Nebula login can't fail the YouTube downloads.
#
# Login: yt-dlp's Nebula password login is broken by a captcha
# (yt-dlp#14248), so this uses the site's login cookie. The secret holds only
# the value of the `nebula_auth.apiToken` cookie. Nebula's site keeps that
# cookie for 365 days; how long the server honours it is unknown. When it stops
# working the login check below fails the unit, and SystemdUnitFailed reports
# it (ytdl-sub itself ignores login errors and exits 0). To renew: sign in on
# nebula.tv in a private window, copy the cookie's value, close the window
# without signing out, and `agenix edit` the secret.
let
  inherit (config.nixarr) mediaDir;
  name = "nebula";
  unit = "ytdl-sub-${name}";
  cfg = config.services.ytdl-sub;

  # As in ./ytdl-sub.nix: shows and working directory on one bind mount, so
  # finished videos are renamed into place rather than copied.
  baseDir = "${mediaDir}/youtube-tv";
  showsDir = "${baseDir}/shows";
  workDir = "${baseDir}/.work-${name}";
  cookieFile = "/run/ytdl-sub/${name}/cookies.txt";

  # Genre and rating -> show -> season number -> name and Nebula season page
  # (nebula.tv/<show>/season/<page>, by default the season's number). The
  # episode number is the position on that page. A new season needs an entry
  # here; new episodes of a listed season don't. TMDB numbers the seasons the
  # same (its specials differ, but ours keep their own titles and dates), and
  # with its id Silo also knows the episodes still to come. Without, its
  # calendar calls the latest episode the season's finale.
  shows = {
    "= Travel | = TV-PG" = {
      "Jet Lag: The Game" = {
        slug = "jetlag";
        tmdb = "258321";
        seasons = {
          # The two-part NYC game between 13 and 14.
          "0" = {
            name = "Specials";
            page = "13-5";
          };
          "1".name = "Connect Four Across America";
          "2".name = "Circumnavigation";
          "3".name = "Tag Eur It";
          "4".name = "Battle 4 America";
          "5".name = "Race To The End Of The World";
          "6".name = "Capture The Flag Across Japan";
          "7".name = "Tag Eur It 2";
          "8".name = "Arctic Escape";
          "9".name = "Hide + Seek";
          "10".name = "AU$TRALIA";
          "11".name = "Tag Eur It 3";
          "12".name = "Hide + Seek: Japan";
          "13".name = "Schengen Showdown";
          "14".name = "Snake";
          "15".name = "Tag: All Stars";
          "16".name = "Hide + Seek: UK";
          "17".name = "Taiwan Rail Rush";
          "18".name = "Stateside Scramble";
          "19".name = "Japanorama";
          "20".name = "Hide + Seek: Italy";
        };
      };
    };
  };

  # yt-dlp's file name for a show: a colon becomes a full-width one.
  showDir = show: "${showsDir}/${lib.replaceStrings [ ":" ] [ "：" ] show}";

  # "~" makes ytdl-sub read the value as override variables.
  subscription =
    show:
    { slug, seasons, ... }:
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
          "${prefix}_url" = "https://nebula.tv/${slug}/season/${season.page or number}";
        }
      ) seasons
    );

  # Jet Lag came from YouTube until 2026-12-31. ytdl-sub's download archive for
  # the show lists those files under their YouTube ids; this gives them the
  # Nebula ids of the same episodes, so they stay where they are (and keep
  # their place in Silo) instead of being downloaded again. The file maps
  # sNN.eMM to Nebula's id, for the episodes out at the time; order and lengths
  # were checked against YouTube's. Does nothing once no YouTube ids are left.
  adopt = pkgs.writeShellScript "${unit}-adopt" ''
    set -eu
    archive=${lib.escapeShellArg "${showDir "Jet Lag: The Game"}/.ytdl-sub-Jet Lag: The Game-download-archive.json"}
    [ -e "$archive" ] || exit 0
    new=$(mktemp "$archive.XXXXXX")
    trap 'rm -f "$new"' EXIT
    ${lib.getExe pkgs.jq} --slurpfile ids ${./ytdl-sub-nebula-jetlag.json} '
      . as $old
      | with_entries(
          (first(.value.file_names[] | capture("/(?<n>s[0-9]+\\.e[0-9]+) ").n) // "") as $n
          | $ids[0][$n] as $id
          | if .value.extractor == "youtube" and $id != null and ($old | has($id) | not)
            then .key = $id | .value.extractor = "nebula"
            else . end
        )
      | if length == ($old | length) then . else error("two files for one episode") end
    ' "$archive" > "$new"
    if ! ${pkgs.diffutils}/bin/cmp -s "$archive" "$new" \
      && ${lib.getExe pkgs.gnugrep} -q '"extractor": "youtube"' "$archive"; then
      [ -e "$archive.youtube" ] || cp -p "$archive" "$archive.youtube"
      chmod 0644 "$new"
      mv "$new" "$archive"
      echo "gave the YouTube downloads their Nebula ids"
    fi
  '';

  # Writes the cookie file, after checking that Nebula still takes the login
  # and that it has a subscription. The secret goes to curl on stdin, not in
  # its arguments.
  login = pkgs.writeShellScript "${unit}-login" ''
    set -euo pipefail
    umask 077
    token=$(tr -d '[:space:]' < "$CREDENTIALS_DIRECTORY/api-token")
    if ! reply=$(printf 'header = "Authorization: Token %s"\n' "$token" \
      | ${lib.getExe pkgs.curl} -sS --fail --retry 5 --retry-delay 10 --max-time 30 \
          -X POST -K - https://users.api.nebula.app/api/v1/authorization/); then
      echo "Nebula refused the login (401: the cookie has expired, renew it as described in ytdl-sub-nebula.nix) or could not be reached" >&2
      exit 1
    fi
    if ! printf '%s' "$reply" | ${lib.getExe pkgs.jq} -e '
      .token | split(".")[1] | gsub("-"; "+") | gsub("_"; "/") | @base64d | fromjson
      | .is_subscribed and (.is_anonymous | not)
    ' > /dev/null; then
      echo "The Nebula login works but has no subscription" >&2
      exit 1
    fi
    printf '# Netscape HTTP Cookie File\nnebula.tv\tFALSE\t/\tTRUE\t2147483647\tnebula_auth.apiToken\t%s\n' "$token" > ${cookieFile}
  '';

  # The info.json saved with each episode has the media URLs, and Nebula's
  # carry an access token (good for a day) with the account's email address in
  # it. The TV presets always write the file (an empty info_json_name breaks
  # the download), and nothing here reads it.
  dropInfoJson = pkgs.writeShellScript "${unit}-drop-info-json" ''
    set -eu
    for dir in ${
      lib.escapeShellArgs (map showDir (lib.concatMap lib.attrNames (lib.attrValues shows)))
    }; do
      [ -d "$dir" ] || continue
      ${lib.getExe pkgs.findutils} "$dir" -name '*.info.json' \
        -exec ${lib.getExe pkgs.gnugrep} -qE '"extractor_key": ?"Nebula"' {} \; -delete
    done
  '';

  # Titles, descriptions, dates and artwork from Nebula, for every episode here
  # whichever site its file came from. See the script.
  metadata =
    pkgs.writers.writePython3Bin "${unit}-metadata"
      {
        flakeIgnore = [ "E501" ];
        makeWrapperArgs = [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath [ pkgs.imagemagick ])
        ];
      }
      (builtins.readFile ./ytdl-sub-nebula-metadata.py);
  metadataShows = pkgs.writeText "${unit}-shows.json" (
    builtins.toJSON (
      lib.concatLists (
        lib.mapAttrsToList (
          group:
          lib.mapAttrsToList (
            name:
            {
              slug,
              tmdb,
              seasons,
            }:
            let
              tags = map (lib.removePrefix "= ") (lib.splitString " | " group);
            in
            {
              inherit name slug tmdb;
              dir = showDir name;
              genre = lib.elemAt tags 0;
              rating = lib.elemAt tags 1;
              seasons = lib.mapAttrs (number: season: season.page or number) seasons;
              names = lib.mapAttrs (_: season: season.name) seasons;
            }
          )
        ) shows
      )
    )
  );
in
{
  # Hand-entered; see the top of this file.
  age.secrets.nebula-api-token.rekeyFile = ../../../secrets/store/romeo/nebula_api_token.age;

  services.ytdl-sub.instances.${name} = {
    enable = true;
    # Between the YouTube runs.
    schedule = "3/6:00";
    readWritePaths = [ baseDir ];
    config.configuration.working_directory = lib.mkForce workDir;
    subscriptions = {
      __preset__ = {
        overrides.tv_show_directory = showsDir;
        # Season pages list trailers, outtakes and extended cuts after the
        # episodes, where they would take the number of an episode that isn't
        # out yet. Since season 14 (June 2025) episodes have sNNeMM slugs;
        # before that (the timestamp) only the titles tell them apart.
        match_filters.filters = [
          "display_id~='-s\\d+e\\d+$'"
          "timestamp<1748736000 & title!~='(?i)trailer|outtakes|layover'"
        ];
        ytdl_options = {
          cookiefile = cookieFile;
          merge_output_format = "mp4";
          # $HOME is /var/empty.
          cachedir = "/var/lib/ytdl-sub/${name}/yt-dlp-cache";
          # Season pages run oldest first, so stopping at the first video we
          # have (the preset's default) would never reach a new episode.
          break_on_existing = false;
        };
        throttle_protection.sleep_per_request_s = {
          min = 2.0;
          max = 4.0;
        };
      };
      # 1080p: ~2 GB an episode.
      "Jellyfin TV Show Collection | Max 1080p" = lib.mapAttrs (_: lib.mapAttrs' subscription) shows;
    };
  };

  systemd.tmpfiles.rules = [ "d ${workDir} 0750 ${cfg.user} ${cfg.group} - -" ];

  systemd.services.${unit} = {
    # A first run takes hours; a deploy must not kill it halfway.
    restartIfChanged = false;
    # After every run, as ytdl-sub rewrites tvshow.nfo with each new episode.
    # Also after a failed one: this needs no login.
    onSuccess = [ "${unit}-metadata.service" ];
    onFailure = [ "${unit}-metadata.service" ];
    unitConfig.RequiresMountsFor = [ baseDir ];
    serviceConfig = {
      LoadCredential = [ "api-token:${config.age.secrets.nebula-api-token.path}" ];
      ExecStartPre = [
        login
        adopt
      ];
      # Also runs when the download failed.
      ExecStopPost = dropInfoJson;
    };
  };

  systemd.services."${unit}-metadata" = {
    description = "Nebula's titles, descriptions and artwork for its shows";
    unitConfig.RequiresMountsFor = [ baseDir ];
    # The download unit's user and sandbox.
    serviceConfig =
      removeAttrs config.systemd.services.${unit}.serviceConfig [
        "ExecStartPre"
        "ExecStopPost"
        "LoadCredential"
        "RuntimeDirectory"
      ]
      // {
        Type = "oneshot";
        ExecStart = lib.mkForce "${lib.getExe metadata} ${metadataShows} /var/lib/ytdl-sub/${name}/metadata.json";
      };
  };
}
