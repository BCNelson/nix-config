{ pkgs, ... }:
let
  # Declared by ../../../../nixos/_mixins/roles/almanac-token.nix. Hardcoded
  # because home-manager cannot see the system's config.age.secrets; this is
  # agenix's default secretsDir.
  tokenFile = "/run/agenix/almanac-token";

  # almanac speaks MCP over HTTP with a bearer token; `almanac bridge` turns
  # that into a stdio server reading the token from the file, so the token
  # never lands in an agent's config.
  launcher = pkgs.writeShellApplication {
    name = "almanac-mcp";
    text = ''
      if [ ! -r ${tokenFile} ]; then
        echo "almanac: ${tokenFile} is missing; this host has no almanac token (see nixos/_mixins/roles/almanac-token.nix)" >&2
        exit 1
      fi
      exec ${pkgs.almanac}/bin/almanac bridge --url https://almanac.h.b.nel.family/mcp --token-file ${tokenFile} "$@"
    '';
  };
in
{
  programs.mcp.servers.almanac = {
    command = "${launcher}/bin/almanac-mcp";
    # ask/remember run a model on romeo; give them room.
    tool_timeout_sec = 900;
  };
}
