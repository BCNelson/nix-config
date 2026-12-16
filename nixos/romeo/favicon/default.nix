# Favicons for romeo's nginx vhosts.
#
# 1. A generic "n" icon for any app that has none. Every vhost whose "/" is a
#    plain proxy gets an exact `location = /favicon.ico` that asks the app
#    first and only falls back to ours when the app answers with an error (or
#    is down). Apps with their own icon keep it.
# 2. Icons skip authentik. On forward-auth vhosts (authentik-forward-auth.nix)
#    every path is gated, so anything fetching an icon without the user's
#    session (Bitwarden's icon service, link previews, a lapsed session) was
#    bounced to the authentik login and picked up authentik's logo instead of
#    the app's. App logos are public, so the icon paths go straight to the app.
#    Server-level allow/deny still applies.
# 3. An explicit default server. Without one nginx used the first server block,
#    `*.cwnel.com`, so h.b.nel.family itself and any name without a vhost got
#    Carter's certificate and his k3s Traefik's bare 404.
#
# Why the locations are written into the vhost's extraConfig rather than its
# `locations`: whether a vhost gets them depends on its "/" location, and a
# definition of `locations` conditioned on `locations` is infinite recursion.
# extraConfig is a separate option, so it can read the merged "/" lazily
# (almanac's proxyPass and its auth come from different modules).
#
# The "/" location's own extraConfig is deliberately not copied: that is where
# auth_request, error_page and app-specific headers live, and none of them
# belong on an icon request.
{
  lib,
  pkgs,
  ...
}: let
  icons =
    pkgs.runCommand "nel-family-favicon" {
      nativeBuildInputs = [pkgs.resvg pkgs.imagemagick];
    } ''
      mkdir -p $out
      cp ${./icon.svg} $out/favicon.svg
      cp ${./index.html} $out/index.html
      for s in 16 32 48 180; do
        resvg -w $s -h $s ${./icon.svg} $s.png
      done
      magick 16.png 32.png 48.png $out/favicon.ico
      cp 180.png $out/apple-touch-icon.png
    '';

  # Only an upstream with no URI part: in an exact-match location nginx
  # replaces the whole request URI with proxy_pass's URI, so
  # "http://host:port/" would fetch "/" instead of "/favicon.ico". Variables
  # (proxy_pass $x) need a resolver and are left alone too.
  plainUpstream = p: p != null && builtins.match "https?://[^/$]+" p != null;

  proxyHeaders = ''
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
  '';

  vhostIcons = {config, ...}: let
    root = config.locations."/" or null;
    upstream =
      if root == null
      then null
      else root.proxyPass;
    gated = root != null && lib.hasInfix "auth_request " root.extraConfig;
    # A vhost that defines its own `= /favicon.ico` location keeps it. (Raw
    # favicon blocks in a vhost's extraConfig can't be detected here, since
    # reading extraConfig while defining it is infinite recursion; nginx
    # rejects the duplicate location at build time if one ever appears.)
    eligible =
      plainUpstream upstream
      && !(config.locations ? "= /favicon.ico");
  in {
    config.extraConfig = lib.mkIf eligible (lib.mkAfter ''
      location = /favicon.ico {
        ${proxyHeaders}
        proxy_pass ${upstream};
        proxy_intercept_errors on;
        error_page 400 401 403 404 405 410 500 502 503 504 = @nel_favicon;
      }
      location @nel_favicon {
        root ${icons};
        try_files /favicon.ico =404;
      }
      ${lib.optionalString gated ''
        location ~ ^/(favicon\.(svg|png)|apple-touch-icon[^/]*\.png)$ {
          ${proxyHeaders}
          proxy_pass ${upstream};
        }
      ''}
    '');
  };
in {
  options.services.nginx.virtualHosts = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule vhostIcons);
  };

  config.services.nginx.virtualHosts = {
    # The apex is what favicon services fall back to for any nel.family name
    # they can't fetch, so it carries the generic page and icon. Its
    # .well-known redirects (GoToSocial's handles) live in
    # services/gotosocial.nix and are untouched.
    "nel.family" = {
      root = icons;
      locations."/".tryFiles = "$uri $uri/ =404";
      extraConfig = ''
        error_page 404 /index.html;
      '';
    };
    "h.b.nel.family" = {
      default = true;
      forceSSL = true;
      enableACME = true;
      acmeRoot = null;
      root = icons;
      locations."/".tryFiles = "$uri $uri/ =404";
      extraConfig = ''
        error_page 404 /index.html;
      '';
    };
    # The bare apex used to reach Carter's Traefik only by being the default
    # server; keep that routing now that h.b.nel.family is the default.
    "*.cwnel.com".serverAliases = ["cwnel.com"];
  };
}
