_:
{
  # An Actual Budget API key (actual-server >= 26.12) for the Actual MCP server,
  # so coding agents can read and edit the household budget. romeo is
  # OpenID-only (nixos/romeo/services/actual.nix: enforceOpenId), so password
  # login is not an option; an API key is the only non-browser credential.
  #
  # Consumed by ../../../home-manager/bcnelson/_mixins/mcp/actual.nix, which
  # hardcodes the default agenix path (/run/agenix/actual-mcp-api-key): it is a
  # home-manager module and cannot see config.age.secrets. Keep the name in sync.
  #
  # Hand-entered: create the key in Actual (https://budget.h.b.nel.family,
  # Settings -> API keys) scoped to the one budget the agents should see, and
  # without the global bank-sync permission. The key carries the budget's full
  # read/write access, and the file is readable by every process running as
  # bcnelson, agents included. Revoke it in the same place.
  age.secrets.actual-mcp-api-key = {
    rekeyFile = ../../../secrets/store/actual_mcp_api_key.age;
    owner = "bcnelson";
    mode = "0400";
  };
}
