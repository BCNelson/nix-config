{
  config,
  lib,
  pkgs,
  ...
}:
# Silo (modules/nixos/silo.nix, pkgs/silo) -- the media server, at
# media.nel.family (Jellyfin's old address; Jellyfin is off, see
# ./default.nix) with authentik sign-in through Silo's OIDC plugin.
# silo.nel.family, where it started, redirects there.
#
# Setup, libraries and settings are declared (`provision`): silo-provision
# owns the local owner account, and people sign in through authentik --
# service_admins as Silo admins. Signup is off, so authentik is the only way
# in for anyone new. Public since 2026-12-20, when it took over
# media.nel.family from Jellyfin (which was public too); set `public` false
# to go back to LAN and Tailscale only.
let
  public = true;

  dataDirs = config.data.dirs;
  inherit (config.nixarr) mediaDir;
  host = "media.nel.family";
  oldHost = "silo.nel.family";
  cfg = config.services.silo;
  creds = "/run/credentials/silo.service";
  dumpDir = "${dataDirs.level2}/silo/database";
in
{
  # SECRET_KEY encrypts the credentials Silo stores and its own backups.
  # Kept in agenix rather than generated in /var/lib/silo (root disk, not
  # backed up), so a rebuilt romeo can still read the database dumps.
  age.secrets.silo-secret-key = {
    rekeyFile = ../../../secrets/store/romeo/silo_secret_key.age;
    generator.script = "alnum";
  };
  # Shared with authentik on whiskey -- same rekeyFile on both sides.
  age.secrets.silo-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/silo_auth_client_secret.age;
    generator.script = "alnum";
  };
  # Hand-entered: the free API key from mdblist.com's preferences, for the
  # silo.mdblist plugin below.
  age.secrets.silo-mdblist-api-key.rekeyFile = ../../../secrets/store/romeo/silo_mdblist_api_key.age;

  services.silo = {
    enable = true;

    # 8080 (audiobookshelf), 8096 (Jellyfin) and 13378 (Audiobookshelf's
    # usual port) are spoken for on romeo.
    port = 8102;
    jellyfinPort = 8103;
    directUdpPort = 8104;
    audiobookshelfPort = 13380;

    secretKeyFile = config.age.secrets.silo-secret-key.path;
    credentials = {
      oidc-client-secret = config.age.secrets.silo-oauth-client-secret.path;
      mdblist-api-key = config.age.secrets.silo-mdblist-api-key.path;
    };

    # Read-only: HolyArrs owns the files.
    mediaDirs = [ mediaDir ];

    environment = {
      SILO_PUBLIC_URL = "https://${host}";
      SILO_SERVER_NAME = "Nelson Family";
      SILO_TRUSTED_PROXIES = "127.0.0.1/32,::1/128";
      # Transcode on the Arc A380 (iHD), the card Jellyfin uses; the B580 is
      # for AI (./ollama.nix). The by-driver name is stable across boots,
      # unlike renderD128/129 (see ./jellyfin.nix for that story).
      SILO_HW_ACCEL = "auto";
      SILO_HW_DEVICE = "/dev/dri/by-driver/i915-render";
      LIBVA_DRIVER_NAME = "iHD";
      LIBVA_DRIVERS_PATH = "${pkgs.intel-media-driver}/lib/dri";
      # No invite-code signup: new people arrive through authentik only.
      SILO_SIGNUP_ENABLED = "false";
      # Recommendations embed with the local Ollama (./ollama.nix), declared
      # under settings.ai_providers below.
      SILO_RECOMMENDATIONS_ENABLED = "true";
      SILO_RECOMMENDATIONS_PROVIDER = "ollama";
      SILO_RECOMMENDATIONS_MODEL = "nomic-embed-text";
    };

    provision = {
      email = "silo@nel.family";
      libraries = {
        # MDBList only enriches (ratings, Common Sense advisory ages) titles
        # the providers above it matched, so it goes last. The rest is
        # Silo's default chain, restated because a declared level is the
        # whole chain.
        Movies = {
          type = "movies";
          paths = [ "${mediaDir}/movies" ];
          providers.movie = [ "nfo" "tmdb" "mdblist" ];
        };
        TV = {
          type = "series";
          paths = [ "${mediaDir}/tv" ];
          # Series level only: advisory ages are per series, and episodes
          # follow their series' rating.
          providers.series = [ "nfo" "tvdb" "tmdb" "mdblist" ];
          # Silo's own intro/credits fingerprinting, as a fallback where
          # TheIntroDB (installed by default) has no markers.
          intro_detection_enabled = true;
        };
        # YouTube channels, Nebula and Dropout shows (./ytdl-sub.nix,
        # ./ytdl-sub-nebula.nix, ./ytdl-sub-dropout.nix). Only the NFOs ytdl-sub
        # writes: TMDB/TVDB would match channel names to unrelated shows.
        # Each channel's NFO carries the content rating its tier cap reads.
        YouTube = {
          type = "series";
          paths = [ "${mediaDir}/youtube-tv/shows" ];
          providers.series = [ "nfo" ];
        };
        Audiobooks = {
          type = "audiobooks";
          paths = [ "${mediaDir}/audiobooks" ];
          # Silo ships no audiobook provider; the plugin is declared below.
          providers.audiobook = [ "audiobook-metadata" ];
        };
      };

      # Everyone lands in a tier by authentik group: `kids`, `teens`, or
      # (the rest of household and extended_family) adults. Admins
      # (service_admins) are never placed and have no limits. Anyone whose
      # groups Silo can't read gets Kids.
      accessGroups = {
        Kids = {
          description = "authentik group kids (managed by Nix)";
          requests_allowed = false;
        };
        Teens.description = "authentik group teens (managed by Nix)";
        Adults.description = "household and extended_family (managed by Nix)";
      };
      groupMapping = {
        rules = [
          { group = "kids"; accessGroup = "Kids"; }
          { group = "teens"; accessGroup = "Teens"; }
          { group = "household"; accessGroup = "Adults"; }
          { group = "extended_family"; accessGroup = "Adults"; }
        ];
        fallback = "Kids";
      };
      # Caps on every profile of the tier's accounts. PG admits G/TV-Y7/
      # TV-PG, PG-13 admits TV-14 (Silo reads a US rating as its whole
      # tier). A cap hides every unrated title, and books are unrated until
      # the audiobook plugin rates them, so no tier sees books until then.
      # Adults' R cap (18) hides adult-only books (rated 21) and the odd
      # movie with no rating -- both on purpose.
      tiers = {
        Kids = {
          max_content_rating = "PG";
          max_advisory_age = 8;
          is_child = true;
        };
        Teens = {
          max_content_rating = "PG-13";
          max_advisory_age = 14;
        };
        Adults.max_content_rating = "R";
      };
      # Shared profiles on Bradley's account for the kids without a login of
      # their own (put a PIN on the main profile in the app).
      profiles.bcnelson = {
        Kids = {
          is_child = true;
          max_content_rating = "PG";
          max_advisory_age = 8;
          requests_allowed = false;
        };
        Teens = {
          max_content_rating = "PG-13";
          max_advisory_age = 14;
        };
      };

      # Requests queue in Silo: nothing is approved by itself, so every
      # request waits as pending until an admin approves it in Silo's admin
      # pages (Requests). Access groups inherit this, and Silo does not
      # auto-approve admins either. The weekly cap (5 a week by default)
      # does not apply to admins.
      requestSettings = {
        requests_enabled = true;
        global_auto_approval_enabled = false;
      };

      # Approved requests go to HolyArrs (../nixarr.nix) as asks in the
      # requester's own HolyArrs name. Both apps sign people in through
      # authentik with sub_mode user_uuid (the silo and holyarrs blueprints
      # on whiskey), so a person has the same OIDC subject in each: the
      # plugin reads it from Silo with `apiKeys.requests-holyarrs`, makes or
      # updates their HolyArrs account from their Silo one, and asks as them
      # (pkgs/holyarrs/key-for-person.patch), so nobody signs in to
      # HolyArrs. HolyArrs approves those asks at once: Silo's admin already
      # did. A Silo account with no authentik identity gets a failed request.
      apiKeys = [ "requests-holyarrs" ];
      uploadedPlugins."bcnelson.requests.holyarrs" = {
        file = lib.getExe pkgs.silo-requests-holyarrs;
        inherit (pkgs.silo-requests-holyarrs) version;
        config.silo = {
          silo_url = "http://127.0.0.1:${toString cfg.port}";
          api_key.siloApiKey = "requests-holyarrs";
          # As the silo.auth.oidc plugin above has it.
          oidc_issuer = "https://auth.nel.family/application/o/silo/";
        };
      };
      requestIntegrations.HolyArrs = {
        plugin = "bcnelson.requests.holyarrs";
        capability = "holyarrs";
        baseUrl = "http://127.0.0.1:${toString config.services.holyarrs.port}";
        # Made by holyarrs-provision (ordered first, below).
        apiKeyFile = "${config.services.holyarrs.dataDir}/api-keys/silo-requests";
        config = {
          supports_4k = false;
          unlinked = "fail";
        };
      };
    };

    # A known type's capabilities are fixed (Ollama: chat and embeddings);
    # only the embedding job is bound to it, above.
    settings.ai_providers.ollama = {
      type = "ollama";
      name = "Ollama (romeo)";
      base_url = "http://${config.services.ollama.host}:${toString config.services.ollama.port}";
    };

    # Applied on every start. Silo downloads plugins from its signed catalog
    # at runtime. No `version`: an unpinned plugin follows Silo's plugin
    # auto-updates (a `version` would pin it there).
    #
    # silo.audiobook-metadata is NOT declared for now: romeo runs a build with
    # content ratings from Audible's audience shelves (branch content-rating
    # of the plugin, uploaded by hand, ratings switched on in its settings),
    # and Silo refuses an upload over a declared plugin. Undeclaring it
    # releases it and keeps the installation. Declare it again, as below,
    # once the official plugin rates books:
    #   settings.plugins."silo.audiobook-metadata".catalog = "silo";

    # Ratings and advisory ages (for profiles' age limits). The free tier is
    # 1000 requests a day; Silo's hourly bulk enrichment batches 100 titles
    # per request and backs off when the quota is spent.
    settings.plugins."silo.mdblist" = {
      catalog = "silo";
      config.account.api_key.fromFile = "${creds}/mdblist-api-key";
    };

    settings.plugins."silo.auth.oidc" = {
      catalog = "silo";
      config = {
        display_name.value = "authentik";
        connection = {
          # authentik's issuer ends in a slash, and the plugin compares it
          # exactly.
          issuer_url = "https://auth.nel.family/application/o/silo/";
          client_id = "silo";
          client_secret.fromFile = "${creds}/oidc-client-secret";
        };
        # Matches the policy bindings in the silo blueprint on whiskey;
        # service_admins are Silo admins.
        access = {
          allowed_groups = lib.concatStringsSep "\n" [ "household" "extended_family" "service_admins" ];
          admin_groups = "service_admins";
        };
      };
      auth_binding = {
        capability_id = "oidc";
        enabled = true;
        auto_provision = true;
        callback = "stable";
      };
    };
  };

  # Library roots are world-readable today; the group keeps it that way if
  # they are ever tightened.
  users.users.silo.extraGroups = [ "media" ];

  ##########################################################################
  # Database dumps (the live cluster is in level2/postgresql; dumps are what
  # borg keeps, as for the other apps). Not services.postgresqlBackup: its
  # location is global and peertube.nix has it.
  ##########################################################################
  systemd = {
    tmpfiles.rules = [
      "d ${dataDirs.level2}/silo 0750 postgres postgres - -"
      "d ${dumpDir}              0750 postgres postgres - -"
    ];
    # silo-provision loads the HolyArrs key holyarrs-provision makes, and
    # fails to start while it is missing. Ordering only: Wants= would run
    # HolyArrs' provisioning again on every Silo restart.
    services.silo-provision.after = [ "holyarrs-provision.service" ];
    services.silo-db-backup = {
      description = "Dump the Silo postgres DB for backup";
      after = [ "postgresql.target" "silo.service" ];
      unitConfig.RequiresMountsFor = [ dumpDir ];
      path = [ config.services.postgresql.package pkgs.coreutils pkgs.findutils ];
      serviceConfig = {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        ts="$(date +%Y%m%d-%H%M%S)"
        pg_dump -Fc -Z 9 -f "${dumpDir}/silo-$ts.dump" silo
        ls -1t "${dumpDir}"/silo-*.dump | tail -n +15 | xargs -r rm -f
      '';
    };
    timers.silo-db-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 03:45:00";
        Persistent = true;
      };
    };
  };

  ##########################################################################
  # nginx (ACME via the host's Porkbun DNS-01 for nel.family)
  ##########################################################################
  # Apps and bookmarks set up while Silo lived here.
  services.nginx.virtualHosts.${oldHost} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    globalRedirect = host;
  };

  services.nginx.virtualHosts.${host} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    http2 = true;
    extraConfig = ''
      # Uploads (subtitles, artwork, backups to restore).
      client_max_body_size 0;
      ${lib.optionalString (!public) ''
        # Not public yet (see PUBLIC above): LAN and Tailscale only. The h.b
        # ingress keeps client addresses, so internet clients are refused.
        # (LAN clients resolve media.nel.family to 192.168.3.7 via unbound.)
        allow 192.168.0.0/16;
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
      ''}
    '';
    # Opened by the authentik tile.
    locations."= /authentik-login" = import ../../_mixins/sso-launch { inherit pkgs; } "silo";
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString cfg.port}";
      proxyWebsockets = true;
      extraConfig = ''
        # Streams and long-polls: don't buffer, don't time out mid-movie.
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
      '';
    };
  };
}
