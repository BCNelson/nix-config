_: {
  # The bearer token for almanac, the personal knowledge graph on romeo
  # (nixos/romeo/services/almanac.nix declares the same rekeyFile).
  #
  # Consumed by ../../../home-manager/bcnelson/_mixins/mcp/almanac.nix (read by
  # the mcpproxy user service at start; restart it after rotating), which
  # hardcodes the default agenix path (/run/agenix/almanac-token): it is a
  # home-manager module and cannot see config.age.secrets. Keep the name in sync.
  #
  # Readable by every process running as bcnelson, agents included: it grants
  # full read/write access to the graph. Rotate with
  # `agenix generate -f -t almanac` then `just rekey`.
  age.secrets.almanac-token = {
    rekeyFile = ../../../secrets/store/shared/almanac_token.age;
    generator.script = "alnum";
    owner = "bcnelson";
    mode = "0400";
  };
}
