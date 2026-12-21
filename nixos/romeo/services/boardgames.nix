# Board games (the boardgames flake input: a Rust server plus its wasm web
# client), public at games.nel.family behind authentik.
#
# The server has no accounts of its own -- anyone who reaches it can create or
# join matches -- so authentik is the gate: its own forward_single provider
# ("boardgames" in nixos/whiskey/services/authentik/blueprints/arr.yaml)
# admits household, extended_family and service_admins. Not the shared "arr"
# forward_domain provider, which admits service_admins only. The outpost picks
# the provider by X-Forwarded-Host (`outpostHost` below; whiskey's
# auth.nel.family passes that header through on /outpost.goauthentik.io).
#
# Matches live in memory and the unit has no state (DynamicUser), so there is
# nothing to back up; a restart ends any games in progress.
{inputs, ...}: let
  host = "games.nel.family";
  # 8080 (audiobookshelf) and 8102-8104 (Silo) are taken.
  port = 8105;
  withAuthentik = import ../authentik-forward-auth.nix;
in {
  imports = [inputs.boardgames.nixosModules.default];

  services.boardgames = {
    enable = true;
    listen = "127.0.0.1:${toString port}";
    inherit port;
  };

  services.nginx.virtualHosts.${host} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    http2 = true;
    locations = withAuthentik {
      outpostHost = host;
      "/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        # /ws is the game connection: a WebSocket that stays open for the
        # whole match (idle ones are closed by the server after 30 minutes),
        # so nginx must not time it out at its 60s default.
        proxyWebsockets = true;
        extraConfig = ''
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };
    };
  };
}
