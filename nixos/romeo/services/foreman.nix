# Foreman workflow engine (pkgs/foreman, module modules/nixos/foreman.nix,
# design in pkgs/foreman/DESIGN.md).
#
# Connections use only credentials romeo already has: the local ollama and
# the cli-proxy-api ChatGPT proxy. Forge, Anthropic/Codex and ntfy
# connections need hand-entered secrets and are added once those exist
# (see pkgs/foreman/README.md, "Deploying on romeo"). The vhost is
# LAN/tailnet-only until OIDC (Authentik) is wired up.
{
  config,
  pkgs,
  ...
}: {
  services.bcnelson.foreman = {
    enable = true;
    host = "foreman.h.b.nel.family";
    # The cluster's own dataset is excluded from borg; per-app dumps in level2
    # are what gets backed up (same as linkwarden, tendant, gotosocial).
    backup.dir = "${config.data.dirs.level2}/foreman/db-dumps";
    podman.enable = true;
    workflows = [./foreman/workflows];

    worker = {
      slots = 4;
      memoryMax = "16G";
    };

    environments = {
      local.packages = with pkgs; [jq curl nix];
      # Rootless container (pasta networking) for steps that should not touch
      # the host.
      box = {
        backend = "podman";
        packages = with pkgs; [jq curl];
        network = "pasta";
        memory = "4g";
        cpus = "2";
      };
    };

    connections = {
      ollama = {
        kind = "ollama";
        url = "http://127.0.0.1:11434/";
      };
      proxy = {
        kind = "openai_compat";
        url = "http://127.0.0.1:8317/v1/";
        tokenFile = config.age.secrets.cli-proxy-api-key.path;
      };
    };
  };
}
