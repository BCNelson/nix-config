{
  config,
  lib,
  pkgs,
  ...
}:
# Silo (modules/nixos/silo.nix, pkgs/silo) -- the media server we are trying
# next to Jellyfin (./jellyfin.nix, media.nel.family), at silo.nel.family
# with authentik sign-in through Silo's OIDC plugin.
#
# Setup, libraries and settings are declared (`provision`): silo-provision
# owns the local owner account, and people sign in through authentik --
# service_admins as Silo admins. Signup is off, so authentik is the only way
# in for anyone new. PUBLIC stays false until the libraries have been seen
# to scan.
let
  public = false;

  dataDirs = config.data.dirs;
  inherit (config.nixarr) mediaDir;
  host = "silo.nel.family";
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

  services.silo = {
    enable = true;

    # 8080 (audiobookshelf), 8096 (Jellyfin) and 13378 (Audiobookshelf's
    # usual port) are spoken for on romeo.
    port = 8102;
    jellyfinPort = 8103;
    directUdpPort = 8104;
    audiobookshelfPort = 13380;

    secretKeyFile = config.age.secrets.silo-secret-key.path;
    credentials.oidc-client-secret = config.age.secrets.silo-oauth-client-secret.path;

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
        Movies = {
          type = "movies";
          paths = [ "${mediaDir}/movies" ];
        };
        TV = {
          type = "series";
          paths = [ "${mediaDir}/tv" ];
          # Silo's own intro/credits fingerprinting, as a fallback where
          # TheIntroDB (installed by default) has no markers.
          intro_detection_enabled = true;
        };
        Audiobooks = {
          type = "audiobooks";
          paths = [ "${mediaDir}/audiobooks" ];
          # Silo ships no audiobook provider; the plugin is declared below.
          providers.audiobook = [ "audiobook-metadata" ];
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
    # Audnexus, Apple Books and AudiobookCovers (the plugin's defaults); its
    # page scrapers (Audible, Storytel, ...) stay off.
    settings.plugins."silo.audiobook-metadata".catalog = "silo";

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
        # (LAN clients resolve silo.nel.family to 192.168.3.7 via unbound.)
        allow 192.168.0.0/16;
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
      ''}
    '';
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
