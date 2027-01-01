# Foreman workflow engine (pkgs/foreman, module modules/nixos/foreman.nix,
# design in pkgs/foreman/DESIGN.md).
#
# Connections: Forgejo through foreman's own JWTs (./foreman/forge.nix), the
# local ollama and the cli-proxy-api ChatGPT proxy. Anthropic/Codex and ntfy
# connections need hand-entered secrets and are added once those exist
# (see pkgs/foreman/README.md, "Deploying on romeo"). The vhost stays
# LAN/tailnet-only; humans log in through Authentik.
{
  config,
  pkgs,
  ...
}: let
  forge = import ./foreman/forge.nix;
in {
  # The OIDC client secret is shared with authentik on whiskey: same
  # rekeyFile on both sides, so the two cannot drift. foreman reads it through
  # LoadCredential (as root, before dropping privileges).
  age.secrets.foreman-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/foreman_auth_client_secret.age;
    generator.script = "alnum";
  };

  # Claude Code subscription token for agent steps (`claude setup-token` on a
  # workstation, pasted with `agenix edit`). Hand-entered: there is no
  # generator, so romeo does not evaluate until it has been created and rekeyed.
  age.secrets.foreman-anthropic = {
    rekeyFile = ./secrets/foreman_anthropic.age;
  };

  # Bearer secrets for the alert and deploy-failure webhooks, shared with the
  # senders on whiskey (Alertmanager in alerting.nix, Cadence in cadence.nix):
  # same rekeyFile on both sides.
  age.secrets.foreman-hook-alertmanager = {
    rekeyFile = ../../../secrets/store/shared/foreman_hook_alertmanager.age;
    generator.script = "alnum";
  };
  age.secrets.foreman-hook-cadence = {
    rekeyFile = ../../../secrets/store/shared/foreman_hook_cadence.age;
    generator.script = "alnum";
  };

  services.bcnelson.foreman = {
    enable = true;
    host = "foreman.h.b.nel.family";
    # The cluster's own dataset is excluded from borg; per-app dumps in level2
    # are what gets backed up (same as linkwarden, tendant, gotosocial).
    backup.dir = "${config.data.dirs.level2}/foreman/db-dumps";
    podman.enable = true;
    # The account already exists as 955 (created before the module pinned a
    # uid); NixOS never renumbers an existing user, and rootless Podman's
    # /run/user/<uid> must match the real uid.
    uid = 955;
    # Forgejo Authorized Integrations trust JWTs from
    # https://foreman.h.b.nel.family/.well-known/openid-configuration.
    issuer.enable = true;
    # Foreman selects one trust rule per issuer. Only these bump jobs on
    # main may trigger the repair workflows with a Forgejo Actions ID token.
    trustedIssuers.forgejo-ci = {
      issuer = "${forge.url}/api/actions";
      audience = forge.issuer;
      claims = {
        repository = "bcnelson/nix-config";
        ref = "refs/heads/main";
        workflow_ref = [
          "bcnelson/nix-config/.forgejo/workflows/update.yml@*"
          "bcnelson/nix-config/.forgejo/workflows/silo.yml@*"
          "bcnelson/nix-config/.forgejo/workflows/opennutrition.yml@*"
        ];
      };
      scopes = ["workflow:flake-bump-fix:trigger" "workflow:silo-bump-fix:trigger" "workflow:opennutrition-bump-fix:trigger"];
    };
    workflows = [./foreman/workflows];

    # /hooks/<workflow>; whiskey reaches the vhost over the tailnet
    # (networking.hosts in nixos/whiskey/default.nix, tailscale-acl.hujson).
    webhooks = {
      alert-triage = {
        kind = "bearer";
        secretFile = config.age.secrets.foreman-hook-alertmanager.path;
      };
      deploy-failure-triage = {
        kind = "bearer";
        secretFile = config.age.secrets.foreman-hook-cadence.path;
      };
    };

    worker = {
      slots = 4;
      memoryMax = "16G";
    };

    environments = {
      # codex through the cli-proxy-api connection, claude-code through the
      # anthropic connection.
      local.packages = with pkgs; [jq curl nix codex claude-code];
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

    oidc = {
      enable = true;
      issuer = "https://auth.nel.family/application/o/foreman/";
      clientSecretFile = config.age.secrets.foreman-oauth-client-secret.path;
      # bcnelson is in service_admins; foreman_operators comes from the
      # blueprint (nixos/whiskey/services/authentik/blueprints/foreman.yaml).
      adminGroup = "service_admins";
      operatorGroup = "foreman_operators";
    };

    connections = {
      # Forgejo trusts foreman's own JWTs (Authorized Integration declared on
      # whiskey from the same ./foreman/forge.nix); no token is stored.
      forgejo = {
        kind = "forgejo";
        inherit (forge) url audience;
      };
      ollama = {
        kind = "ollama";
        url = "http://127.0.0.1:11434/";
      };
      proxy = {
        kind = "openai_compat";
        url = "http://127.0.0.1:8317/v1/";
        tokenFile = config.age.secrets.cli-proxy-api-key.path;
      };
      # Subscription mode: CLAUDE_CODE_OAUTH_TOKEN can't be read by --bare,
      # so the driver isolates Claude by hand (empty HOME, its own MCP
      # config, no hooks or project settings). Picked up by default by every
      # `driver: claude` step.
      anthropic = {
        kind = "anthropic";
        tokenFile = config.age.secrets.foreman-anthropic.path;
        env = "CLAUDE_CODE_OAUTH_TOKEN";
      };
    };
  };
}
