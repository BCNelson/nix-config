_: {
  # almanac speaks MCP over HTTP with a bearer token, so it is a plain mcpproxy
  # upstream. (It used to be a stdio server running `almanac bridge`, which put
  # the whole almanac server crate in every workstation's closure and rebuilt
  # it on each apply whenever pkgs/almanac changed.)
  #
  # Declared by ../../../../nixos/_mixins/roles/almanac-token.nix. Hardcoded
  # because home-manager cannot see the system's config.age.secrets; this is
  # agenix's default secretsDir. mcpproxy reads it at start and resolves the
  # ${env:...} reference at runtime, so the token never lands in the store or
  # in mcp_config.json.
  services.mcpproxy.secretFiles.ALMANAC_TOKEN = "/run/agenix/almanac-token";

  services.mcpproxy.upstreams.almanac = {
    url = "https://almanac.h.b.nel.family/mcp";
    headers.Authorization = "Bearer \${env:ALMANAC_TOKEN}";
  };

  # ask/remember run a model on romeo and can take minutes; mcpproxy's tool-call
  # timeout is global (default 2m), not per upstream.
  services.mcpproxy.settings.call_tool_timeout = "15m";
}
