{ config, lib, ... }:
let
  port = 8098;
  domain = "llm.h.b.nel.family";
  stateDir = "/var/lib/bifrost";

  # Bifrost is the one LLM endpoint on romeo. Every consumer presents its own
  # virtual key (VK); Bifrost picks the upstream, enforces that key's model
  # allowlist, and falls back between upstreams:
  #
  #   ollama    local models on the B580 (./ollama.nix), loopback
  #   cliproxy  ./cli-proxy-api.nix: ChatGPT/Codex and Claude *subscription*
  #             logins behind an OpenAI-compatible surface, loopback
  #   openai, anthropic, gemini   metered API keys
  #
  # Callers send BARE model names ("gpt-6-sol", "gemma4:12b", "claude-...").
  # With a VK that lists several providers for a model, Bifrost picks the
  # highest-weight one as primary and appends the rest as fallbacks. The
  # subscription routes carry weight 1 and the metered API routes weight 0, so
  # a request rides the subscription and only lands on (billed) API keys when
  # cli-proxy-api fails -- rate limited, logged out, down. A caller that sends
  # an explicit "provider/model" pins that provider and gets no fallback.
  #
  # Keys come from two places, and both survive restarts:
  #   - declarative: `consumers` below. Each gets a generated agenix secret,
  #     handed to Bifrost via env.VK_<NAME> and to the consumer by path.
  #   - runtime: created in the Bifrost UI (https://${domain}) or its
  #     management API, e.g. for Home Assistant, herdr-voice on sierra, Zed,
  #     one-off tests. They live in config.db.
  # That works because source_of_truth is "split": config.json (rewritten from
  # the Nix store on every start by the module) is reconciled into config.db
  # per entity, keeping UI/API edits unless the matching file entity changed.
  # Split mode never PRUNES: deleting a consumer here leaves its VK active in
  # config.db -- revoke it in the UI too.
  #
  # Claude via cliproxy is a pooled Claude Pro/Max login, which Anthropic's
  # consumer terms forbid (account-ban risk, accepted knowingly). Keep it to
  # the keys that list `claude` below so the blast radius stays visible; the
  # anthropic API key is the sanctioned route and the fallback.

  ollamaModels = config.services.ollama.loadModels;

  # Model families each upstream serves. RE2, matched case-insensitively
  # against the whole bare model name. They must not overlap between ollama
  # and the hosted providers, or a bare name could route to the wrong one.
  gptModels = "regex:^(gpt-|codex-|o[0-9]).*";
  claudeModels = "regex:^claude-.*";

  # Provider configs a VK can be granted, by capability.
  grants = {
    local = [
      {
        provider = "ollama";
        allowed_models = ollamaModels;
        key_ids = [ "*" ];
        weight = 1;
      }
    ];
    gpt = [
      {
        provider = "cliproxy";
        allowed_models = [ gptModels ];
        key_ids = [ "*" ];
        weight = 1;
      }
      {
        provider = "openai";
        allowed_models = [ gptModels ];
        key_ids = [ "*" ];
        weight = 0;
      }
    ];
    claude = [
      {
        provider = "cliproxy";
        allowed_models = [ claudeModels ];
        key_ids = [ "*" ];
        weight = 1;
      }
      # Disabled for now: only the OpenAI API key is set up. Uncomment
      # together with the anthropic secret, env var and provider below.
      # {
      #   provider = "anthropic";
      #   allowed_models = [ claudeModels ];
      #   key_ids = [ "*" ];
      #   weight = 0;
      # }
    ];
    # Disabled for now (no Gemini API key yet); also re-add "gemini" to
    # librechat's grants and the gemini secret, env var and provider below.
    # gemini = [
    #   {
    #     provider = "gemini";
    #     allowed_models = [ geminiModels ];
    #     key_ids = [ "*" ];
    #     weight = 1;
    #   }
    # ];
  };

  # Declarative consumers on romeo. `grants` picks from the set above; a
  # consumer reads its key at config.age.secrets."llm-key-<name>".path.
  #
  # `monthlyBudget` is in dollars, per calendar month. Only the metered API
  # fallback counts: cliproxy has no price, so subscription requests cost 0.
  # Once it is spent the key is refused everywhere, the subscription included,
  # until the month turns (or the budget is raised here or in the UI).
  consumers = {
    librechat.grants = [ "local" "gpt" "claude" ]; # + "gemini" once enabled
    goose.grants = [ "local" "gpt" ];
    openclaw.grants = [ "local" "gpt" ];
    tendant.grants = [ "local" "gpt" ];
    # Local models only, for now (nixos/romeo/services/almanac.nix).
    almanac.grants = [ "local" ];
    # Household-facing apps, so anyone signed in can cause spending.
    opengym = {
      grants = [ "gpt" ];
      monthlyBudget = 5;
    };
    opennutrition = {
      grants = [ "gpt" ];
      monthlyBudget = 5;
    };
    # Not yet: foreman still talks to cli-proxy-api directly, because its
    # Codex steps use the Responses API and that path through Bifrost is
    # unverified. Add `foreman.grants = [ "local" "gpt" ];` when it moves.
  };

  envName = name: "VK_" + lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name);

  # Two grants can name the same provider (cliproxy serves gpt and claude);
  # a VK takes one provider_config per provider, so merge their allowlists.
  providerConfigs = grantNames:
    let
      all = lib.concatMap (g: grants.${g}) grantNames;
      byProvider = lib.groupBy (pc: pc.provider) all;
    in
    lib.mapAttrsToList
      (provider: pcs: {
        inherit provider;
        allowed_models = lib.unique (lib.concatMap (pc: pc.allowed_models) pcs);
        key_ids = [ "*" ];
        inherit ((builtins.head pcs)) weight;
      })
      byProvider;

  hex32 = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\\n'";
in
{
  age.secrets =
    lib.mapAttrs'
      (name: _: lib.nameValuePair "llm-key-${name}" {
        rekeyFile = ./secrets + "/llm_key_${lib.replaceStrings [ "-" ] [ "_" ] name}.age";
        generator.script = hex32;
      })
      consumers
    // {
      # Dashboard and management API login (user "admin").
      bifrost-admin-password = {
        rekeyFile = ./secrets/bifrost_admin_password.age;
        generator.script = hex32;
      };
      # Encrypts provider keys and VKs at rest in config.db. Cannot be rotated
      # without wiping config.db (and with it every runtime-created key).
      bifrost-encryption-key = {
        rekeyFile = ./secrets/bifrost_encryption_key.age;
        generator.script = hex32;
      };
      # Metered API keys, entered by hand (agenix edit).
      openai-api-key.rekeyFile = ./secrets/openai_api_key.age;
      # anthropic-api-key.rekeyFile = ./secrets/anthropic_api_key.age;
      # gemini-api-key.rekeyFile = ./secrets/gemini_api_key.age;
    };

  # Bifrost only accepts VK values that start with "sk-bf-": anything else in
  # config.json is silently replaced by a random key at startup, and the
  # consumer's copy stops working. The agenix secrets are bare hex, so the
  # prefix is added here: llm-vk-<name> is the key a consumer presents (read by
  # systemd LoadCredential as root, hence root 0400), and bifrost-env below
  # gets the same prefix. Consumers that build their own env template prefix
  # it themselves (goose.nix, openclaw.nix).
  age-template.files =
    lib.mapAttrs'
      (name: _: lib.nameValuePair "llm-vk-${name}" {
        vars.KEY = config.age.secrets."llm-key-${name}".path;
        mode = "0400";
        content = "sk-bf-$KEY";
      })
      consumers
    // {
  # Read by systemd (as root) before the DynamicUser starts, so root-owned
  # 0400 is enough.
  bifrost-env = {
    vars =
      {
        ADMIN_PASSWORD = config.age.secrets.bifrost-admin-password.path;
        ENCRYPTION_KEY = config.age.secrets.bifrost-encryption-key.path;
        CLI_PROXY_KEY = config.age.secrets.cli-proxy-api-key.path;
        OPENAI_KEY = config.age.secrets.openai-api-key.path;
        # ANTHROPIC_KEY = config.age.secrets.anthropic-api-key.path;
        # GEMINI_KEY = config.age.secrets.gemini-api-key.path;
      }
      // lib.mapAttrs' (name: _: lib.nameValuePair (envName name) config.age.secrets."llm-key-${name}".path) consumers;
    mode = "0400";
    content = ''
      BIFROST_ADMIN_PASSWORD=$ADMIN_PASSWORD
      BIFROST_ENCRYPTION_KEY=$ENCRYPTION_KEY
      CLI_PROXY_API_KEY=$CLI_PROXY_KEY
      OPENAI_API_KEY=$OPENAI_KEY
    ''
    # + ''
    #   ANTHROPIC_API_KEY=$ANTHROPIC_KEY
    #   GEMINI_API_KEY=$GEMINI_KEY
    # ''
    + lib.concatMapStrings (name: "${envName name}=sk-bf-\$${envName name}\n") (lib.attrNames consumers);
  };
    };

  services.bifrost = {
    enable = true;
    host = "127.0.0.1";
    inherit port stateDir;
    environmentFile = config.age-template.files.bifrost-env.path;

    # World-readable in the store: secrets only as env.* references.
    settings = {
      source_of_truth = "split";
      encryption_key = "env.BIFROST_ENCRYPTION_KEY";

      client = {
        enforce_auth_on_inference = true;
        enable_logging = true;
        # Request metadata (model, tokens, cost, latency, key) is logged;
        # prompts and completions are not.
        disable_content_logging = true;
      };

      config_store = {
        enabled = true;
        type = "sqlite";
        config.path = "${stateDir}/config.db";
      };

      providers = {
        ollama.keys = [
          {
            name = "romeo";
            value = "";
            models = [ "*" ];
            weight = 1.0;
            ollama_key_config.url = "http://127.0.0.1:11434";
          }
        ];

        # OpenAI-shaped custom provider. Bifrost appends /v1/chat/completions
        # etc. itself, so base_url is the bare origin.
        cliproxy = {
          custom_provider_config.base_provider_type = "openai";
          network_config = {
            base_url = "http://127.0.0.1:8317";
            # A cold subscription request with high reasoning effort can take
            # minutes before the first byte.
            default_request_timeout_in_seconds = 600;
          };
          keys = [
            {
              name = "cli-proxy-api";
              value = "env.CLI_PROXY_API_KEY";
              models = [ "*" ];
              weight = 1.0;
            }
          ];
        };

        openai.keys = [
          {
            name = "api";
            value = "env.OPENAI_API_KEY";
            models = [ "*" ];
            weight = 1.0;
          }
        ];
        # Disabled until their API keys are entered.
        # anthropic.keys = [
        #   {
        #     name = "api";
        #     value = "env.ANTHROPIC_API_KEY";
        #     models = [ "*" ];
        #     weight = 1.0;
        #   }
        # ];
        # gemini.keys = [
        #   {
        #     name = "api";
        #     value = "env.GEMINI_API_KEY";
        #     models = [ "*" ];
        #     weight = 1.0;
        #   }
        # ];
      };

      governance = {
        auth_config = {
          is_enabled = true;
          admin_username = "admin";
          admin_password = "env.BIFROST_ADMIN_PASSWORD";
        };

        virtual_keys =
          lib.mapAttrsToList
            (name: c: {
              id = "vk-${name}";
              inherit name;
              description = "Declared in nixos/romeo/services/bifrost.nix";
              value = "env.${envName name}";
              is_active = true;
              provider_configs = providerConfigs c.grants;
            }
            // lib.optionalAttrs (c ? monthlyBudget) { calendar_aligned = true; })
            consumers;

        budgets =
          lib.mapAttrsToList
            (name: c: {
              id = "budget-${name}";
              virtual_key_id = "vk-${name}";
              max_limit = c.monthlyBudget;
              reset_duration = "1M";
            })
            (lib.filterAttrs (_: c: c ? monthlyBudget) consumers);
      };
    };
  };

  systemd.services.bifrost = {
    # Bifrost fetches its pricing datasheet over HTTPS at startup and exits if
    # that fails with nothing cached. romeo resolves through its own unbound,
    # which can still be starting at boot (see graphene-ota.nix).
    after = [ "unbound.service" "ollama.service" "cli-proxy-api.service" ];
    wants = [ "ollama.service" "cli-proxy-api.service" ];
  };

  # LAN + tailnet only, like the other *.h.b.nel.family services. The API is
  # VK-authenticated and the dashboard has its own admin login, so no
  # forward-auth (which would break API clients).
  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    extraConfig = ''
      allow 100.64.0.0/10;
      allow 192.168.0.0/16;
      deny all;
      client_max_body_size 64m;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
      proxyWebsockets = true;
      extraConfig = ''
        # Long generations and streamed tokens: no 60s cutoff, no buffering.
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_buffering off;
      '';
    };
  };
}
