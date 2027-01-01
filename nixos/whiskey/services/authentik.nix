{
  config,
  inputs,
  libx,
  pkgs,
  ...
}: let
  # authentik-nix's components with our patches added to the Python source
  # (see services.authentik.authentikComponents below for why this scope).
  authentikScope =
    inputs.authentik-nix.legacyPackages.${pkgs.stdenv.hostPlatform.system}.authentikComponents.overrideScope
    (_final: prev: {
      patches =
        prev.patches
        ++ [
          # 12-hour grace period after sign-in during which session bindings
          # aren't checked (see blueprints/03-session-duration.yaml).
          ./authentik/patches/session-binding-grace.patch
        ];
    });

  # Shared family Migadu SMTP password (git-crypt sensitive.nix), reused by
  # mealie/vikunja/vaultwarden. authenticates as admin@nel.family on :465 SSL.
  smtp_password = libx.getSecret ../../sensitive.nix "smtp_password";
in {
  ##########################################################################
  # Secrets (agenix-rekey)
  #
  # authentik runs as a DynamicUser, so there is no static "authentik" user at
  # agenix-activation time. environmentFile is consumed via systemd
  # EnvironmentFile (read by root before privilege drop), so secrets stay
  # root-owned — do NOT set owner = "authentik".
  ##########################################################################

  # Django SECRET_KEY. Generated.
  age.secrets.authentik-secret-key = {
    rekeyFile = ./secrets/authentik_secret_key.age;
    generator.script = {pkgs, ...}: "${pkgs.openssl}/bin/openssl rand -base64 50";
  };

  # Initial akadmin bootstrap password (first-login admin). Generated.
  age.secrets.authentik-bootstrap-password = {
    rekeyFile = ./secrets/authentik_bootstrap_password.age;
    generator.script = "passphrase";
    bitwarden = {
      name = "Authentik akadmin";
      username = "akadmin";
    };
  };

  # OAuth2 client secret for the gotosocial provider — REUSED from the existing
  # shared store so the gotosocial service's secret file is unchanged.
  age.secrets.gotosocial-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/gotosocial_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the openGym provider — same rekeyFile as
  # nixos/romeo/services/opengym.nix, so the two sides can never drift.
  age.secrets.opengym-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/opengym_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the openNutrition provider — same rekeyFile as
  # nixos/romeo/services/opennutrition.nix.
  age.secrets.opennutrition-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/opennutrition_auth_client_secret.age;
    generator.script = "alnum";
  };

  age.secrets.peertube-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/peertube_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the tendant provider — same rekeyFile as
  # nixos/romeo/services/tendant.nix, so the two sides can never drift.
  age.secrets.tendant-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/tendant_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the openPRM provider — same rekeyFile as
  # nixos/romeo/services/openprm.nix, so the two sides can never drift.
  age.secrets.openprm-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/openprm_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the Linkwarden provider — same rekeyFile as
  # nixos/romeo/services/linkwarden.nix, so the two sides can never drift.
  age.secrets.linkwarden-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/linkwarden_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secret for the Grafana provider. Grafana (grafana.nix) runs
  # as its static `grafana` user on this host and reads the file directly
  # through its group; authentik gets it via the env file below.
  age.secrets.grafana-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/grafana_auth_client_secret.age;
    generator.script = "alnum";
    group = "grafana";
    mode = "0440";
  };

  # OAuth2 client secret for the Forgejo provider. Forgejo (forgejo.nix) is on
  # this host too; its provisioner gets the file through LoadCredential.
  age.secrets.forgejo-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/forgejo_auth_client_secret.age;
    generator.script = "alnum";
  };

  # OAuth2 client secrets for apps that came over from kanidm. Each reuses the
  # shared store file its app reads on romeo, so the two sides can never
  # drift; the names are kept from kanidm.nix so the rekeyed outputs still
  # match. Only authentik's env template (rendered as root) reads them here.
  age.secrets.audiobookshelf-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/audiobookshelf_auth_client_secret.age;
    generator.script = "alnum";
  };
  age.secrets.immich-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/immich_auth_client_secret.age;
    generator.script = "alnum";
  };
  age.secrets.romm-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/romm_auth_client_secret.age;
    generator.script = "alnum";
  };
  age.secrets.actual-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/actual_auth_client_secret.age;
    generator.script = "alnum";
  };
  age.secrets.mealie-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/mealie_auth_client_secret.age;
    generator.script = "alnum";
  };
  # OAuth2 client secret for the foreman provider — same rekeyFile as
  # nixos/romeo/services/foreman.nix, so the two sides can never drift.
  age.secrets.foreman-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/foreman_auth_client_secret.age;
    generator.script = "alnum";
  };
  age.secrets.paperless-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/paperless_auth_client_secret.age;
    generator.script = "alnum";
  };
  # OAuth2 client secret for the Silo provider — same rekeyFile as
  # nixos/romeo/services/silo.nix, so the two sides can never drift.
  age.secrets.silo-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/silo_auth_client_secret.age;
    generator.script = "alnum";
  };
  # OAuth2 client secret for the HolyArrs provider — same rekeyFile as
  # nixos/romeo/nixarr.nix, so the two sides can never drift.
  age.secrets.holyarrs-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/holyarrs_auth_client_secret.age;
    generator.script = "alnum";
  };
  # OAuth2 client secret for the qui (qBittorrent UI) provider — same
  # rekeyFile as nixos/romeo/nixarr.nix.
  age.secrets.qui-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/qui_auth_client_secret.age;
    generator.script = "alnum";
  };

  # Single env file assembled from the individual secrets. The names on the
  # right of `vars` are shell variables substituted into `content`.
  age-template.files.authentik-env = {
    vars = {
      SECRET_KEY = config.age.secrets.authentik-secret-key.path;
      BOOTSTRAP_PASSWORD = config.age.secrets.authentik-bootstrap-password.path;
      GOTOSOCIAL_SECRET = config.age.secrets.gotosocial-oauth-client-secret.path;
      GRAFANA_SECRET = config.age.secrets.grafana-oauth-client-secret.path;
      OPENGYM_SECRET = config.age.secrets.opengym-oauth-client-secret.path;
      OPENNUTRITION_SECRET = config.age.secrets.opennutrition-oauth-client-secret.path;
      PEERTUBE_SECRET = config.age.secrets.peertube-oauth-client-secret.path;
      TENDANT_SECRET = config.age.secrets.tendant-oauth-client-secret.path;
      LINKWARDEN_SECRET = config.age.secrets.linkwarden-oauth-client-secret.path;
      AUDIOBOOKSHELF_SECRET = config.age.secrets.audiobookshelf-oauth-client-secret.path;
      ROMM_SECRET = config.age.secrets.romm-oauth-client-secret.path;
      ACTUAL_SECRET = config.age.secrets.actual-oauth-client-secret.path;
      MEALIE_SECRET = config.age.secrets.mealie-oauth-client-secret.path;
      PAPERLESS_SECRET = config.age.secrets.paperless-oauth-client-secret.path;
      IMMICH_SECRET = config.age.secrets.immich-oauth-client-secret.path;
      FOREMAN_SECRET = config.age.secrets.foreman-oauth-client-secret.path;
      SILO_SECRET = config.age.secrets.silo-oauth-client-secret.path;
      HOLYARRS_SECRET = config.age.secrets.holyarrs-oauth-client-secret.path;
      QUI_SECRET = config.age.secrets.qui-oauth-client-secret.path;
      OPENPRM_SECRET = config.age.secrets.openprm-oauth-client-secret.path;
      FORGEJO_SECRET = config.age.secrets.forgejo-oauth-client-secret.path;
    };
    content = ''
      AUTHENTIK_SECRET_KEY=$SECRET_KEY
      AUTHENTIK_BOOTSTRAP_PASSWORD=$BOOTSTRAP_PASSWORD
      AUTHENTIK_BOOTSTRAP_EMAIL=bradley@nel.family
      GOTOSOCIAL_OAUTH_CLIENT_SECRET=$GOTOSOCIAL_SECRET
      GRAFANA_OAUTH_CLIENT_SECRET=$GRAFANA_SECRET
      OPENGYM_OAUTH_CLIENT_SECRET=$OPENGYM_SECRET
      OPENNUTRITION_OAUTH_CLIENT_SECRET=$OPENNUTRITION_SECRET
      PEERTUBE_OAUTH_CLIENT_SECRET=$PEERTUBE_SECRET
      TENDANT_OAUTH_CLIENT_SECRET=$TENDANT_SECRET
      LINKWARDEN_OAUTH_CLIENT_SECRET=$LINKWARDEN_SECRET
      AUDIOBOOKSHELF_OAUTH_CLIENT_SECRET=$AUDIOBOOKSHELF_SECRET
      ROMM_OAUTH_CLIENT_SECRET=$ROMM_SECRET
      ACTUAL_OAUTH_CLIENT_SECRET=$ACTUAL_SECRET
      MEALIE_OAUTH_CLIENT_SECRET=$MEALIE_SECRET
      PAPERLESS_OAUTH_CLIENT_SECRET=$PAPERLESS_SECRET
      IMMICH_OAUTH_CLIENT_SECRET=$IMMICH_SECRET
      FOREMAN_OAUTH_CLIENT_SECRET=$FOREMAN_SECRET
      SILO_OAUTH_CLIENT_SECRET=$SILO_SECRET
      HOLYARRS_OAUTH_CLIENT_SECRET=$HOLYARRS_SECRET
      QUI_OAUTH_CLIENT_SECRET=$QUI_SECRET
      OPENPRM_OAUTH_CLIENT_SECRET=$OPENPRM_SECRET
      FORGEJO_OAUTH_CLIENT_SECRET=$FORGEJO_SECRET
    '';
  };

  ##########################################################################
  # authentik (authentik-nix). Manages its own PostgreSQL + Redis.
  ##########################################################################
  services.authentik = {
    enable = true;
    createDatabase = true;
    environmentFile = config.age-template.files.authentik-env.path;

    # Built from authentik-nix's *own* scope (its nixpkgs), exactly like the
    # module's default, so frontend/rust/pythonEnv stay the cached upstream
    # builds -- a scope built from our pkgs would rebuild them all, V8
    # included, which whiskey can't do. The scope's `patches` only feed
    # staticWorkdirDeps (a linkFarm whose authentik/ is what the server and
    # worker import, ahead of the venv's copy), so patching Python costs
    # seconds. manage and migrate are rebuilt as wrappers around it.
    authentikComponents = {
      inherit
        (authentikScope.authentikComponents)
        manage
        staticWorkdirDeps
        migrate
        pythonEnv
        frontend
        gopkgs
        rust
        ;
    };

    # We terminate TLS at our own nginx vhost using the shared porkbun-ACME
    # defaults, so the module's bundled nginx is disabled.
    nginx.enable = false;

    # The worker's HTTP server defaults to [::1]:9001, which collides with
    # Prometheus (services.prometheus.port = 9001 in monitoring.nix) and
    # crashes the worker on bind. Move it off 9001; Prometheus was there first.
    worker.listenHTTP = "[::1]:9002";

    # Our custom blueprints (referenced via !Find from the upstream defaults),
    # merged into blueprints_dir as real files by modules/nixos/authentik-blueprints.
    extraBlueprints = [ ./authentik/blueprints ];

    settings = {
      disable_startup_analytics = true;
      avatars = "initials";
      # GeoIP/ASN lookups for the login stages' geoip_binding (see
      # authentik/blueprints/03-session-duration.yaml); they also put a
      # location on login events. Upstream defaults to MaxMind GeoLite2 files
      # under /geoip, which don't exist here and need a licence key; DB-IP's
      # lite databases are free, GeoIP2-compatible, and refreshed monthly by
      # nixpkgs. Without them a geo-bound session is signed out on its first
      # IP change ("geoip.missing").
      events.context_processors = {
        geoip = "${pkgs.dbip-city-lite}/share/dbip/dbip-city-lite.mmdb";
        asn = "${pkgs.dbip-asn-lite}/share/dbip/dbip-asn-lite.mmdb";
      };
      email = {
        host = "smtp.migadu.com";
        port = 465;
        username = "admin@nel.family";
        password = smtp_password;
        use_ssl = true;
        use_tls = false;
        from = "admin@nel.family";
      };
    };
  };

  ##########################################################################
  # nginx vhost (reuses security.acme.defaults from roles/server/nginx.nix).
  # authentik's server listens on https://localhost:9443 (self-signed; nginx
  # does not verify upstream certs by default).
  ##########################################################################
  services.nginx.virtualHosts."auth.nel.family" = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    extraConfig = ''
      client_max_body_size 512M;
    '';
    # Custom branding assets (e.g. the animated login background) served
    # directly from the nix store, same-origin so authentik's CSP (img-src
    # 'self') allows them. Referenced from the default brand's
    # branding_default_flow_background in authentik/blueprints/branding.yaml.
    # Longest-prefix match means this wins over the "/" proxy for these paths.
    locations."/custom-static/" = {
      alias = "${./authentik/static}/";
      extraConfig = ''
        access_log off;
        expires 30d;
        add_header Cache-Control "public, immutable";
      '';
    };
    locations."/" = {
      proxyPass = "https://localhost:9443";
      proxyWebsockets = true;
    };
    # The embedded outpost picks its provider by X-Forwarded-Host, falling
    # back to Host. romeo's forward-auth vhosts all reach it here as
    # Host: auth.nel.family; one with its own forward_single provider says
    # which vhost it is in X-Forwarded-Host (`outpostHost` in
    # nixos/romeo/authentik-forward-auth.nix). recommendedProxySettings would
    # overwrite that with $host, so the headers are set here instead. A
    # browser that comes here directly sends none, and nginx drops the empty
    # value, so it lands on the shared forward_domain provider as before.
    # Any proxy_set_header here drops every one inherited from http level,
    # so X-Forwarded-Server is restated too (gixy 0.13 rejects the build
    # otherwise: proxy_set_header_redefinition).
    locations."/outpost.goauthentik.io" = {
      proxyPass = "https://localhost:9443";
      recommendedProxySettings = false;
      extraConfig = ''
        proxy_set_header X-Forwarded-Server $hostname;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $http_x_forwarded_host;
        proxy_http_version 1.1;
      '';
    };
  };

  # Idle timeout for authentik sessions, which authentik doesn't have: its
  # session expiry is a fixed date set at sign-in (365 days, see
  # authentik/blueprints/03-session-duration.yaml). Expire any session nobody
  # has used for 30 days, so a lost or abandoned device doesn't stay signed in
  # for the rest of the year.
  #
  # last_used is bumped whenever authentik saves the session, which happens on
  # every flow it runs (each SSO redirect through auth.nel.family) and on every
  # IP change of a geo-bound session. A browser that only talks to an app
  # whose own session is still valid doesn't touch authentik, so "idle" here
  # means "hasn't needed authentik for 30 days".
  #
  # This only moves expires to now(). Session loads already ignore expired
  # rows, and authentik's own clean_expired_models task then deletes them
  # through the ORM, along with their authenticatedsession rows (a raw DELETE
  # would trip that foreign key).
  systemd.services.authentik-idle-sessions = {
    description = "Expire authentik sessions idle for 30 days";
    after = ["postgresql.service"];
    requires = ["postgresql.service"];
    startAt = "hourly";
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
    };
    script = ''
      ${config.services.postgresql.package}/bin/psql -d authentik -v ON_ERROR_STOP=1 -c "
        UPDATE authentik_core_session
           SET expires = now(), expiring = true
         WHERE last_used < now() - interval '30 days'
           AND (expires IS NULL OR expires > now())"
    '';
  };

  # Through the public name on purpose: this covers the cert and nginx as
  # well as authentik itself. ready/ is authentik's own health check (database
  # and cache reachable); the flow page proves it can actually serve a login.
  services.bcnelson.checks.authentik-login = {
    description = "authentik is healthy and serving its login flow";
    runtimeInputs = [pkgs.curl];
    script = ''
      curl -fsS -m 15 -o /dev/null https://auth.nel.family/-/health/ready/
      curl -fsS -m 15 -o /dev/null https://auth.nel.family/if/flow/default-authentication-flow/
    '';
    alert = {
      severity = "critical";
      summary = "authentik login is down";
      description = "auth.nel.family is not serving its login flow, so sign-in is broken for every app that uses it for SSO.";
    };
  };
}
