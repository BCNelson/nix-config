# Edge hardening for every host that runs the shared nginx role (whiskey,
# romeo, vor). Each of them takes connections straight from the internet: no
# proxy, load balancer or CDN sits in front, so nothing a client sends about
# "who it really is" can be trusted.
{
  config,
  lib,
  ...
}: let
  # Login endpoints that get the POST rate limit, by vhost. Each gets its own
  # prefix location proxying to the same upstream as the vhost's "/", so only
  # the limit differs. All on whiskey today; a name no host serves is a no-op.
  loginPaths = {
    # authentik: every identification/password/MFA submit is a POST here.
    # (authentik's reputation policy, blueprints/05-login-reputation.yaml,
    # refuses an IP after 5 net failures; this caps the raw request rate.)
    "auth.nel.family" = "/api/v3/flows/executor/";
    "git.bcnelson.dev" = "/user/login";
    "grafana.b.nel.family" = "/login";
    # Bitwarden clients sign in (and refresh) through the token endpoint.
    "vault.nel.family" = "/identity/connect/token";
  };

  # Paths only vulnerability scanners ask for: WordPress, phpMyAdmin, a
  # leaked .env or a repo checked out at the web root, the PHPUnit RCE. None of
  # our apps serve them (Nextcloud is PHP, so .php in general is NOT blocked;
  # .git is matched at the root only, because Forgejo serves /owner/repo.git).
  # 444 closes the connection without a response, so they learn nothing.
  scannerPaths = lib.concatStringsSep "|" [
    ''^/(?:wp-admin|wp-content|wp-includes|phpmyadmin|pma)(?:/|$)''
    ''^/(?:wp-login|xmlrpc)\.php$''
    ''^/\.env''
    ''^/\.git(?:/|$)''
    ''/vendor/phpunit/''
  ];

  hardenVhost = {
    name,
    config,
    ...
  }: let
    root = config.locations."/";
  in {
    # Priority 100 puts it ahead of the vhost's own regex locations (nginx
    # takes the first regex that matches), e.g. a PHP handler on Nextcloud.
    config.locations."~ ${scannerPaths}" = {
      priority = 100;
      return = "444";
    };

    # Keyed on the vhost *name* only: deciding from config.locations while
    # defining config.locations would be infinite recursion. Every vhost in
    # loginPaths has a "/" location; its values are read lazily.
    config.locations.${loginPaths.${name} or "/__unused__"} = lib.mkIf (loginPaths ? ${name}) {
      inherit (root) proxyPass proxyWebsockets recommendedProxySettings;
      extraConfig = ''
        limit_req zone=nel_login burst=30 nodelay;
        limit_req_status 429;
      '';
    };
  };

  # A host that already has a default vhost (romeo: h.b.nel.family, which
  # answers on purpose) keeps it.
  hasDefault = lib.any (v: v.default) (lib.attrValues config.services.nginx.virtualHosts);
  listens = config.services.nginx.defaultListenAddresses;
in {
  options.services.nginx.virtualHosts = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule hardenVhost);
  };

  config.services.nginx = {
    # nginx in nixpkgs is built with headers-more (ngx_headers_more) already.
    #
    # Drop every client-supplied "real client IP" header before anything is
    # proxied. The recommended proxy include sets X-Forwarded-For to
    # $proxy_add_x_forwarded_for, which *appends* to whatever the client sent,
    # and apps that read the first entry (HolyArrs, Silo, Forgejo, openGym's
    # audit log) would log, rate-limit and geolocate an address the client
    # chose. With the input header gone, $proxy_add_x_forwarded_for is just
    # $remote_addr, in every location, including ones that set their own
    # headers -- so no per-vhost override is needed (and the include, which
    # lands after a location's extraConfig, can't undo it). Locations that set
    # nothing pass none of these at all.
    #
    # X-Forwarded-Host is deliberately kept: romeo's forward-auth subrequests
    # name their vhost with it for authentik's outpost (authentik.nix,
    # /outpost.goauthentik.io).
    #
    # Tested 2026-12-25 against nginx 1.30.9: a spoofed X-Forwarded-For (one
    # header or two) reaches the upstream as the peer address only.
    commonHttpConfig = ''
      more_clear_input_headers X-Forwarded-For X-Real-IP Forwarded CF-Connecting-IP True-Client-IP X-Client-IP;

      # Login rate limit: POSTs only (an empty key is never limited), per
      # client IP. Generous for people (30/min, bursts of 30), but it turns a
      # spray like 2026-11-05's (~9.5k attempts in 6h) into a trickle.
      map $request_method $nel_login_limit_key {
        POST    $binary_remote_addr;
        default "";
      }
      limit_req_zone $nel_login_limit_key zone=nel_login:10m rate=30r/m;
      # limit_req_status is set per location, not here: romeo's attestation
      # module already sets it at http level, and a second one there is a
      # fatal "duplicate" (took romeo's nginx down on 2026-12-25).
    '';

    # Requests for a name we don't serve (bare IP, scanners guessing Host)
    # used to land on whichever vhost nginx loaded first. Close them instead;
    # ssl_reject_handshake refuses TLS without needing a certificate, so the
    # handshake doesn't hand out one of our real names either.
    appendHttpConfig = lib.mkIf (!hasDefault) ''
      server {
        ${lib.concatMapStrings (a: ''
          listen ${a}:80 default_server;
          listen ${a}:443 ssl default_server;
        '') listens}
        ssl_reject_handshake on;
        return 444;
      }
    '';
  };
}
