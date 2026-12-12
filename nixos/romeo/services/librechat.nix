{ config, lib, ... }:
let
  dataDirs = config.data.dirs;
  port = 3080;
  domain = "ai.h.b.nel.family";
in
{
  # LibreChat replaces open-webui on ai.h.b.nel.family. The old open-webui data
  # is untouched at ${dataDirs.level5}/open-webui if it ever needs recovering.

  # Symmetric key + IV LibreChat uses to encrypt user-supplied credentials (API
  # keys stored per-user) at rest in Mongo. CREDS_KEY is 32 bytes, CREDS_IV is
  # 16 bytes, both hex-encoded -- LibreChat validates the lengths at startup.
  # Rotating either one makes every stored user credential undecryptable.
  age.secrets.librechat-creds-key = {
    rekeyFile = ./secrets/librechat_creds_key.age;
    generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\\n'";
  };
  age.secrets.librechat-creds-iv = {
    rekeyFile = ./secrets/librechat_creds_iv.age;
    generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 16 | ${pkgs.coreutils}/bin/tr -d '\\n'";
  };

  # Session signing. Rotating these just logs everyone out.
  age.secrets.librechat-jwt-secret = {
    rekeyFile = ./secrets/librechat_jwt_secret.age;
    generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\\n'";
  };
  age.secrets.librechat-jwt-refresh-secret = {
    rekeyFile = ./secrets/librechat_jwt_refresh_secret.age;
    generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\\n'";
  };

  age.secrets.meilisearch-master-key = {
    rekeyFile = ./secrets/meilisearch_master_key.age;
    generator.script = { pkgs, ... }: "${pkgs.openssl}/bin/openssl rand -base64 36 | ${pkgs.coreutils}/bin/tr -d '\\n'";
  };

  services.librechat = {
    enable = true;
    dataDir = "${dataDirs.level5}/librechat";

    # Pulls in services.mongodb (unfree SSPL; channelsConfig.allowUnfree covers
    # it) and points MONGO_URI at mongodb://localhost:27017.
    enableLocalDB = true;

    # Wires SEARCH=true, MEILI_HOST, and the MEILI_MASTER_KEY credential for us.
    meilisearch.enable = true;

    # Do NOT set openFirewall: the module's implementation references a
    # nonexistent `cfg.port` and fails to evaluate. nginx fronts this anyway.
    env = {
      HOST = "127.0.0.1";
      PORT = port;
      DOMAIN_CLIENT = "https://${domain}";
      DOMAIN_SERVER = "https://${domain}";

      # Needed to create the first account, since users live in Mongo and there
      # is no declarative way to seed one. Flip to false once you have signed up.
      ALLOW_REGISTRATION = true;
      ALLOW_EMAIL_LOGIN = true;
      ALLOW_SOCIAL_LOGIN = false;

      # RAG_API_URL is deliberately unset: LibreChat's rag_api (Python +
      # pgvector) has no NixOS module, so there is no document-embedding
      # pipeline here. Uploads still work for vision-capable models.
    };

    credentials = {
      CREDS_KEY = config.age.secrets.librechat-creds-key.path;
      CREDS_IV = config.age.secrets.librechat-creds-iv.path;
      JWT_SECRET = config.age.secrets.librechat-jwt-secret.path;
      JWT_REFRESH_SECRET = config.age.secrets.librechat-jwt-refresh-secret.path;
      # LibreChat's virtual key for the Bifrost gateway (./bifrost.nix), which
      # routes to Ollama, the cli-proxy-api subscriptions and the metered API
      # keys. The module exports every credential into the process environment
      # before exec, which is what makes ''${LLM_GATEWAY_KEY} below resolve.
      LLM_GATEWAY_KEY = config.age-template.files.llm-vk-librechat.path;
    };

    # Becomes librechat.yaml.
    settings = {
      # The module defaults to 1.2.1, which LibreChat 0.8.6 logs as outdated.
      version = "1.3.12";
      cache = true;
      interface = {
        modelSelect = true;
        parameters = true;
        presets = true;
      };
      # One endpoint for everything: Bifrost lists every model this key may
      # use (Ollama's, GPT and Claude via the subscriptions with API-key
      # fallback, Gemini). Model names are bare -- "gpt-6-sol", "qwen3.5:9b" --
      # and Bifrost picks the provider; see the header of ./bifrost.nix.
      endpoints.custom = [
        {
          name = "Gateway";
          apiKey = "\${LLM_GATEWAY_KEY}";
          baseURL = "http://127.0.0.1:8098/v1";
          models = {
            # Fixed list of BARE names rather than fetch = true: Bifrost's
            # /v1/models lists every route provider-prefixed
            # ("anthropic/claude-...", "openai/gpt-..."), and picking one of
            # those pins the metered API key and skips the subscription. Bare
            # names ride the subscription with the API key as fallback.
            default =
              [
                # What the ChatGPT subscription serves (cli-proxy-api
                # /v1/models, 2026-12); first entry is the default.
                "gpt-6-sol"
                "gpt-6-luna"
                "gpt-6-astra"
                "gpt-6.1-sol"
                "gpt-6.2-sol"
                "gpt-6.3-astra"
                "gpt-5.6-sol"
                "gpt-5.6-luna"
                "gpt-5.6-terra"
                # Claude: once the Claude login is in cli-proxy-api (or the
                # anthropic API key is enabled in ./bifrost.nix).
                # "claude-opus-5-5"
                # "claude-sonnet-5-5"
                # "claude-haiku-5-5"
                # Gemini: once the gemini API key is enabled in ./bifrost.nix.
                # "gemini-3.1-pro-preview"
                # "gemini-3.5-flash"
              ]
              ++ lib.filter (m: m != "nomic-embed-text") config.services.ollama.loadModels;
            fetch = false;
          };
          titleConvo = true;
          titleModel = "current_model";
          modelDisplayLabel = "Gateway";
        }
      ];
    };
  };

  systemd.services.librechat = {
    after = [ "zfs-import.target" "mongodb.service" "bifrost.service" ];
    requires = [ "zfs-import.target" "mongodb.service" ];
    wants = [ "bifrost.service" ];
  };

  # Keep the database on the vault next to the app data rather than the module
  # default of /var/db/mongodb on the root pool.
  services.mongodb.dbpath = "${dataDirs.level5}/librechat-mongodb";
  systemd.services.mongodb = {
    after = [ "zfs-import.target" ];
    requires = [ "zfs-import.target" ];
  };

  # The Meilisearch index is derived from Mongo and can be rebuilt, so it stays
  # on the module default (/var/lib/meilisearch) rather than the vault.
  services.meilisearch.masterKeyFile = config.age.secrets.meilisearch-master-key.path;

  services.nginx.virtualHosts."${domain}" = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    extraConfig = ''
      client_max_body_size 0;
      #Allow access from Tailscale network
      allow 100.64.0.0/10;
      #Allow access from local network
      allow 192.168.0.0/16;
      deny all;
    '';
    locations = {
      "/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        proxyWebsockets = true;
      };
    };
  };
}
