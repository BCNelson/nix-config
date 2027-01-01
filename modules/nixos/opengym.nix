{
  config,
  lib,
  pkgs,
  ...
}:
# openGym — self-hosted gym & body-weight tracker, run natively instead of from
# upstream's compose stack. Three pieces on ONE origin: the API on loopback, the
# prebuilt SPA, and the exercise media, all fronted by a single nginx vhost.
#
# The single-origin part is not a style choice. WebAuthn binds a passkey to the
# exact hostname it was created on, so the moment /api answers somewhere other
# than the app, every passkey stops verifying.
#
# The package is nixpkgs' own. nixpkgs also has a services.opengym module; this
# one stays because it keeps the data on a dataset of our choosing, sandboxes the
# API much harder, and fits the shared nginx.
#
# Exercised end-to-end by pkgs/opengym/nixos-test.nix — anything added here that
# can break at runtime should grow an assertion there.
let
  cfg = config.services.bcnelson.opengym;
  inherit (lib) mkIf mkOption mkEnableOption types optionalAttrs;

  scheme =
    if cfg.useACME
    then "https"
    else "http";

  boolEnv = b:
    if b
    then "1"
    else "0";

  # Upstream's security headers, CSP included. The CSP allows index.html's one
  # inline script by its hash, which changes between releases, so it is read from
  # the release being served: a copy here would leave a blank page after some
  # future update. If upstream moves it, the site loses its CSP, which the VM
  # test catches, rather than romeo failing to build.
  securityHeaders = pkgs.runCommand "opengym-security-headers.conf" {} ''
    {
      echo 'add_header X-Frame-Options "DENY" always;'
      echo 'add_header X-Content-Type-Options "nosniff" always;'
      echo 'add_header Referrer-Policy "same-origin" always;'
      csp=$(sed -n 's/^ENV CONTENT_SECURITY_POLICY="\(.*\)"$/\1/p' ${cfg.package.src}/web/Dockerfile || true)
      if [ -n "$csp" ]; then
        echo "add_header Content-Security-Policy \"$csp\" always;"
      fi
    } > $out
  '';

  # One-time move off our old OIDC patch (openGym 1.2.9), which stored the
  # authentik subject as `oidc_sub`. Upstream looks for `oidc = {iss, sub}` and
  # would otherwise greet everyone with a new, empty profile. Runs before every
  # start and does nothing once converted. `oidc_sub` is kept so that going back
  # to the old version still works. Delete after 2027-03.
  adoptPatchedProfiles = pkgs.writeShellScript "opengym-adopt-oidc-sub" ''
    set -eu
    db=${cfg.dataDir}/db.json
    [ -e "$db" ] || exit 0
    jq=${lib.getExe pkgs.jq}
    "$jq" -e 'any(.users[]?; .oidc_sub and (.oidc | not))' "$db" > /dev/null || exit 0
    backup=${cfg.dataDir}/before-builtin-oidc
    if [ ! -e "$backup" ]; then
      mkdir "$backup.tmp"
      cp -p ${cfg.dataDir}/*.json "$backup.tmp/"
      mv "$backup.tmp" "$backup"
    fi
    "$jq" --arg iss ${lib.escapeShellArg cfg.oidc.issuer} '
      .users |= map(
        if .oidc_sub and (.oidc | not) then
          .oidc = {iss: $iss, sub: .oidc_sub, linked: (now | todate)}
          # The group gave them admin, so losing the group has to take it away.
          | if .admin then .adminFrom = "oidc" else . end
        else . end
      )' "$db" > "$db.new"
    mv "$db.new" "$db"
    echo "moved profiles to the built-in OIDC sign-in; previous data in $backup"
  '';

  # The AI Coach has no environment settings: upstream keeps them in coach.json,
  # written by the admin page, with the key encrypted under the instance secret.
  # So this writes them through the release's own config module, before every
  # start. Only what is declared is overwritten; the limits, job log and other
  # providers' settings stay as the admin page left them.
  configureCoach = pkgs.writeText "opengym-configure-coach.mjs" ''
    import crypto from 'node:crypto';
    import fs from 'node:fs';
    import path from 'node:path';

    // As server.js does on a first start, which has not happened yet by now.
    const secret = path.join(process.env.DATA_DIR, 'secret');
    if (!fs.existsSync(secret)) fs.writeFileSync(secret, crypto.randomBytes(32).toString('hex'), { mode: 0o600 });

    const { baseUrl, model, account } = ${builtins.toJSON {inherit (cfg.coach) baseUrl model account;}};
    const coach = await import('${cfg.package}/lib/opengym/coach/config.js');
    coach.save({ enabled: true, provider: 'compatible', authMode: 'instance' });
    coach.saveOptions('compatible', { baseUrl });
    coach.saveModel('compatible', model);
    const token = process.env.COACH_API_KEY;
    coach.saveAuth('compatible', token
      ? { type: 'apikey', account, data: coach.encrypt({ token }), connectedAt: new Date().toISOString() }
      : null);
  '';
in {
  options.services.bcnelson.opengym = {
    enable = mkEnableOption "openGym gym and body-weight tracker";

    package = lib.mkPackageOption pkgs "opengym" {};

    webPackage = mkOption {
      type = types.package;
      default = cfg.package.frontend;
      defaultText = lib.literalExpression "config.services.bcnelson.opengym.package.frontend";
      description = "Prebuilt openGym frontend, served as static files.";
    };

    mediaPackage = mkOption {
      type = types.package;
      default = cfg.package.media;
      defaultText = lib.literalExpression "config.services.bcnelson.opengym.package.media";
      description = ''
        Exercise stills and animations, served at /exercise-media/. Licensed by
        Gym visual for use in openGym only.
      '';
    };

    host = mkOption {
      type = types.str;
      example = "gym.example.com";
      description = ''
        Public hostname. Used as the nginx virtual host, as the WebAuthn relying
        party id, and to build ORIGIN. Changing it after passkeys exist
        invalidates every one of them.
      '';
    };

    useACME = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Terminate TLS with an ACME certificate. Turning this off serves plain
        HTTP, which browsers only accept passkeys over for localhost — it exists
        for tests and for setups that terminate TLS further out.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 3111;
      description = "Port the API listens on, for nginx. Keep it closed in the firewall.";
    };

    dataDir = mkOption {
      type = types.path;
      example = "/var/lib/opengym";
      description = ''
        Where accounts, passkeys, per-user workout state, the session-signing
        secret and the audit log live. Back this up: it is the whole instance.
      '';
    };

    inviteOnly = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Require an invite code for a new profile. This turns away first-time
        sign-ins through {option}`oidc` too, since there is nowhere to type a
        code mid-redirect, so turn it off where the provider decides who gets in
        and use {option}`oidc.only` to close the other doors.
      '';
    };

    allowGuest = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Offer "continue without account", which keeps everything in the browser
        and never touches the server. Off by default for the same reason as
        {option}`inviteOnly`.
      '';
    };

    environmentFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Extra environment for the unit, read by systemd as root before the
        privilege drop. This is where OIDC_CLIENT_SECRET belongs — anything put
        in {option}`extraEnvironment` lands in the world-readable store instead.
      '';
    };

    extraEnvironment = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {
        SESSION_DAYS = "30";
      };
      description = ''
        Additional environment variables. Goes into the nix store, so never
        secrets — see {option}`environmentFile`.
      '';
    };

    coach = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run the AI Coach on an OpenAI-compatible endpoint. If the endpoint
          wants a key, put it in {option}`environmentFile` as COACH_API_KEY.
          Applied at every start, so changing these on the admin page only
          lasts until then.
        '';
      };

      baseUrl = mkOption {
        type = types.str;
        example = "https://llm.example.com/v1";
        description = ''
          Base URL of the endpoint. People are asked before their data goes to
          it, unless its host is a private address or a .local/.lan name.
        '';
      };

      model = mkOption {
        type = types.str;
        description = "Model name to request.";
      };

      account = mkOption {
        type = types.str;
        default = "";
        description = "Whose account pays, as shown to people in the Coach.";
      };
    };

    oidc = {
      enable = mkEnableOption "OpenID Connect sign-in alongside passkeys";

      issuer = mkOption {
        type = types.str;
        example = "https://auth.example.com/application/o/opengym/";
        description = ''
          Issuer URL. The discovery document is read from
          `<issuer>/.well-known/openid-configuration`.
        '';
      };

      clientId = mkOption {
        type = types.str;
        default = "opengym";
        description = "OAuth2 client id registered with the provider.";
      };

      name = mkOption {
        type = types.str;
        default = "SSO";
        description = ''
          Provider name shown on the sign-in button ("Sign in with …").
        '';
      };

      only = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Make the provider the only way in: passkey and password sign-up are
          refused at the endpoint. Admins can still sign in with a passkey they
          added earlier, so a provider outage does not lock them out.
        '';
      };

      scopes = mkOption {
        type = types.listOf types.str;
        default = ["openid" "profile" "email"];
        description = ''
          Scopes to request. On authentik there is no dedicated groups scope —
          membership rides inside `profile`, so {option}`adminGroups` needs it.
        '';
      };

      adminGroups = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["service_admins"];
        description = ''
          Groups from the `groups` claim whose members are admins, re-evaluated at
          every sign-in, so removing someone from the group demotes them. The
          instance's owner, and anyone an admin promoted by hand, stays admin.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        # The unit hides everything beside the data directory by mounting a
        # tmpfs over its parent. A dataDir directly under / would put that tmpfs
        # on the root filesystem and take /nix with it.
        assertion = builtins.dirOf cfg.dataDir != "/";
        message = ''
          services.bcnelson.opengym.dataDir must be at least two levels deep
          (got "${cfg.dataDir}"): its parent directory is replaced by a tmpfs in
          the service's mount namespace.
        '';
      }
      {
        assertion = cfg.oidc.enable -> cfg.environmentFile != null;
        message = ''
          services.bcnelson.opengym.oidc requires environmentFile to be set:
          the client secret has to reach the unit as OIDC_CLIENT_SECRET and
          must not be written into the nix store.
        '';
      }
    ];

    users.users.opengym = {
      isSystemUser = true;
      group = "opengym";
      description = "openGym API";
    };
    users.groups.opengym = {};

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0700 opengym opengym - -"
    ];

    systemd.services.opengym-api = {
      description = "openGym API";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];

      # Without this the service will happily start before the data directory's
      # filesystem is mounted, find no db.json, and come up as a blank instance
      # that people can register into — then the real data reappears underneath
      # when the dataset mounts. Refusing to start is the only safe behaviour.
      unitConfig.RequiresMountsFor = cfg.dataDir;

      environment =
        {
          # Upstream listens on every interface with no way to narrow it, so the
          # firewall is what makes nginx the only way in from outside. Never
          # open this port: TRUST_PROXY below believes whoever connects.
          PORT = toString cfg.port;
          DATA_DIR = cfg.dataDir;

          # WebAuthn relying party. RP_ID is the bare hostname and ORIGIN the
          # full URL; a mismatch does not error, it just makes every passkey fail
          # to verify. ORIGIN being https is also what flips the session cookie
          # to Secure.
          RP_ID = cfg.host;
          ORIGIN = "${scheme}://${cfg.host}";
          RP_NAME = "openGym";

          INVITE_ONLY = boolEnv cfg.inviteOnly;
          ALLOW_GUEST = boolEnv cfg.allowGuest;

          # nginx overwrites X-Forwarded-For and drops CF-Connecting-IP below, so
          # the addresses reaching the audit log are the real peer. Network only:
          # enough to tell one source from another, not where a person is.
          AUDIT_IP = "net";
          # Same header, for the per-address sign-in throttle.
          TRUST_PROXY = "1";
        }
        // optionalAttrs cfg.oidc.enable {
          OIDC_ISSUER = cfg.oidc.issuer;
          OIDC_CLIENT_ID = cfg.oidc.clientId;
          OIDC_LABEL = cfg.oidc.name;
          OIDC_ONLY = boolEnv cfg.oidc.only;
          OIDC_SCOPES = lib.concatStringsSep " " cfg.oidc.scopes;
          OIDC_ROLE_MAP = lib.concatMapStringsSep "," (g: "admin=${g}") cfg.oidc.adminGroups;
        }
        // cfg.extraEnvironment;

      serviceConfig =
        {
          ExecStart = lib.getExe cfg.package;
          User = "opengym";
          Group = "opengym";
          Restart = "on-failure";
          RestartSec = 5;
          UMask = "0077";

          ################################################################
          # Hardening. Asserted in the VM test, which fails the build if the
          # exposure score regresses.
          #
          # This is a single-file Node process that reads and writes JSON in
          # one directory, listens on one loopback port, and makes outbound
          # HTTPS to the identity provider and to browser push services. It
          # needs nothing else, so nothing else is left reachable.
          ################################################################

          # Everything read-only, /home and /root gone, and the data directory's
          # parent replaced by an empty tmpfs so that whatever else lives beside
          # it is not merely read-only but absent from this process's view.
          # BindPaths then punches back through for the one directory it owns.
          ProtectSystem = "strict";
          ProtectHome = true;
          TemporaryFileSystem = [(builtins.dirOf cfg.dataDir)];
          BindPaths = [cfg.dataDir];
          ReadWritePaths = [cfg.dataDir];
          PrivateTmp = true;

          NoNewPrivileges = true;
          CapabilityBoundingSet = [""];
          RestrictSUIDSGID = true;
          PrivateUsers = true;

          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectClock = true;
          ProtectHostname = true;
          ProtectControlGroups = true;
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictNamespaces = true;
          LockPersonality = true;
          RestrictRealtime = true;
          RemoveIPC = true;
          KeyringMode = "private";
          PrivateDevices = true;
          DevicePolicy = "closed";

          # AF_UNIX is not optional despite there being no unix socket in the
          # app: glibc resolves hostnames by talking to nscd over one, so
          # dropping it breaks DNS and with it both SSO and push. SocketBind*
          # limits what may be listened on to the single port served; outbound
          # connections are unaffected.
          #
          # There is deliberately no IPAddressDeny/Allow pair. Egress has to
          # reach the identity provider and, for push, whatever addresses the
          # browser push services resolve to today — a set that changes under
          # us. An allow-list built from those would fail closed at the worst
          # possible moment, and an IPAddressAllow with no matching Deny is a
          # no-op that only looks like a control.
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
          SocketBindAllow = ["tcp:${toString cfg.port}"];
          SocketBindDeny = ["any"];

          # MemoryDenyWriteExecute is deliberately absent and must stay absent:
          # V8 JITs, so a W^X policy kills node at startup.
          SystemCallArchitectures = "native";
          SystemCallFilter = ["@system-service" "~@privileged" "~@resources" "~@obsolete"];
          SystemCallErrorNumber = "EPERM";

          # Blast radius if it is ever made to misbehave. The real process sits
          # around 80 MB with a handful of threads.
          MemoryMax = "512M";
          TasksMax = 64;
          LimitNOFILE = 4096;
        }
        // {
          ExecStartPre =
            lib.optional cfg.oidc.enable adoptPatchedProfiles
            # "-": a release that moves its config module costs the Coach's
            # settings, not the whole app. The VM test catches it.
            ++ lib.optional cfg.coach.enable "-${lib.getExe pkgs.nodejs-slim} ${configureCoach}";
        }
        // optionalAttrs (cfg.environmentFile != null) {
          EnvironmentFile = cfg.environmentFile;
        };
    };

    services.nginx = {
      enable = true;
      virtualHosts."${cfg.host}" = {
        forceSSL = cfg.useACME;
        enableACME = cfg.useACME;
        acmeRoot =
          if cfg.useACME
          then null
          else "/var/lib/acme/acme-challenge";
        http2 = true;
        root = "${cfg.webPackage}";

        locations = let
          api = {
            proxyPass = "http://127.0.0.1:${toString cfg.port}";

            # Deliberately off. The recommended snippet is appended AFTER
            # extraConfig and sets X-Forwarded-For to $proxy_add_x_forwarded_for,
            # which prepends whatever the client sent — and openGym reads the
            # FIRST entry of that header as the caller's address for its audit
            # log. Left on, anyone could write any address they liked into the
            # log just by sending the header themselves.
            recommendedProxySettings = false;
          };
          apiHeaders = ''
            proxy_http_version 1.1;

            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;
            # Never pass a client-supplied Cloudflare header through: it is
            # first in the API's list of places to look for the caller, ahead
            # of the two above, so leaving it alone would undo them.
            proxy_set_header CF-Connecting-IP "";

            proxy_read_timeout 300s;
            proxy_send_timeout 300s;
          '';
          # An add_header in a location drops every inherited one, so each
          # location below that sets its own repeats the security headers.
          static = cacheControl: ''
            include ${securityHeaders};
            add_header Cache-Control "${cacheControl}";
          '';
        in {
          # These follow upstream's web/nginx.conf.template.
          #
          # ^~ so that the regex locations further down can never win over this
          # one. A regex match beats the longest prefix match in nginx unless
          # the prefix is marked ^~, which would silently turn any future /api/…
          # path ending in .json into a static file lookup instead of a proxied
          # request.
          "^~ /api/" =
            api
            // {
              # The app syncs whole-state JSON documents; the API caps a body at
              # 5 MB itself and answers 413 above that, so match rather than
              # undercut it.
              extraConfig =
                apiHeaders
                + ''
                  client_max_body_size 5M;
                '';
            };

          # People's own photos and videos (100 MB at most), passed through as
          # they arrive: the API checks size, quota and type while it streams.
          "^~ /api/media/" =
            api
            // {
              extraConfig =
                apiHeaders
                + ''
                  client_max_body_size 112M;
                  proxy_request_buffering off;
                  proxy_buffering off;
                '';
            };

          # Exercise stills and animations, straight out of the nix store.
          "^~ /exercise-media/" = {
            alias = "${cfg.mediaPackage}/";
            extraConfig = ''
              access_log off;
              ${static "public, max-age=2592000, immutable"}
              add_header Cross-Origin-Resource-Policy "same-origin" always;
            '';
          };

          # Screens live behind the hash, so an unknown path is a typo or a stale
          # link. Serving index.html there would be a blank page, because its
          # asset URLs are relative.
          "/" = {
            tryFiles = "$uri $uri/ @root";
            extraConfig = "include ${securityHeaders};";
          };
          "@root".return = "302 /$is_args$args";

          # Vite puts a content hash in these names. Before the rule below,
          # since the first matching regex wins.
          "~* /assets/[^/]+-[A-Za-z0-9_-]+\\.(js|css)$" = {
            priority = 900;
            extraConfig = static "public, max-age=31536000, immutable";
          };

          # The app shell is revalidated every load so a rebuild shows up
          # immediately rather than after a cache expiry nobody can clear
          # remotely.
          "~* \\.(js|css|json|html)$".extraConfig = static "no-cache, must-revalidate";
        };

        extraConfig = ''
          gzip on;
          gzip_types text/plain text/css application/json application/javascript image/svg+xml;
          gzip_vary on;
          gzip_min_length 1024;
        '';
      };
    };
  };
}
