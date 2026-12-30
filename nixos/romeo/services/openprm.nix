{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
# openPRM (Home First's personal relationship manager), the Rust rewrite: one
# binary with the web client embedded, one strict TOML file rendered by the
# homefirst module (nix/modules/openprm.nix), and a Postgres database with
# row-level security (the module creates the `openprm` role and database and
# the NOLOGIN `openprm_app` role the migrations use). Same shape as tendant
# (./tendant.nix); first deployed 2026-12-29 with an empty database.
let
  dataDirs = config.data.dirs;
  host = "prm.nel.family";
in {
  imports = [inputs.homefirst.nixosModules.openprm];

  # Shared with authentik on whiskey — same rekeyFile on both sides.
  age.secrets.openprm-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/openprm_auth_client_secret.age;
    generator.script = "alnum";
    # The module hands it to the unit with LoadCredential (read as root).
  };

  services.homefirst.openprm = {
    enable = true;

    # No `openprm check-config` at build time: unlike tendant's, it opens every
    # file the settings name, and the OIDC secret only exists at run time
    # (/run/credentials). A schema mistake shows up at start-up instead.
    checkConfig = false;

    oidc.clientSecretFile = config.age.secrets.openprm-oauth-client-secret.path;

    settings = {
      # Not the upstream default 8081: fastenhealth's podman port mapping
      # (127.0.0.1:8081, fastenhealth.nix) holds it. conmon keeps the port as a
      # bound socket that never listens, so `ss -l` shows it as free; check
      # with `ss -tuan` before picking a port here.
      server.listen = "127.0.0.1:8091";

      # Sign-in only through authentik (no password login, no dev_login). The
      # blueprint (nixos/whiskey/services/authentik/blueprints/openprm.yaml)
      # admits service_admins and household, and adds an `openprm` claim
      # {member, role, guardians} like tendant's, so household members are
      # created on first sign-in. People listed in `users` are matched by
      # oidc_subject (authentik sends the user UUID as `sub`).
      auth.oidc = {
        issuer = "https://auth.nel.family/application/o/openprm/";
        client_id = "openprm";
        display_name = "nel.family";
        scopes = ["openid" "email" "profile" "openprm"];
        household_claim = "openprm";
      };
      users = [
        {
          display_name = "Bradley";
          email = "bradley@nel.family";
          oidc_subject = "2c626942-e026-4334-9f6a-082c2819ecbb";
          admin = true;
        }
      ];

      # Captures are personal notes about people: they are read only by the
      # local model on romeo's Ollama (./ollama.nix), never a hosted one.
      # local_only refuses any provider not marked `local`.
      providers = [
        {
          id = "ollama";
          kind = "ollama";
          base_url = "http://127.0.0.1:11434";
          local = true;
          timeout_secs = 300;
        }
      ];
      models = [
        {
          id = "gemma";
          provider = "ollama";
          model = "gemma4:12b";
          # As in tendant.nix: gemma4's hidden reasoning otherwise eats the
          # answer budget.
          thinking = false;
        }
      ];
      extraction = {
        model = "gemma";
        local_only = true;
      };

      reminders = {
        timezone = "America/Denver";
        remind_at = "08:00";
      };

      # homefirst.cloud, as tendant uses it: the Google Contacts import goes
      # through it. Unset, openPRM never contacts the cloud. An admin then links
      # the server in the app (Settings -> Home First Cloud); the link is sealed
      # with /var/lib/openprm/server.key, which openprm-backup copies.
      cloud.addr = "connect.homefirst.cloud:443";

      # tendant (./tendant.nix) acts for household members with its app key:
      # MCP calls, and (relations = true) the background feed of people and
      # conversations it follows. The private half is the agenix secret
      # tendant-openprm-app-key; its generator wrote this public half.
      trusted_apps = [
        {
          id = "tendant";
          public_key = lib.removeSuffix "\n" (builtins.readFile ../../../secrets/store/romeo/tendant_openprm_app_key.pub);
          relations = true;
        }
      ];
    };

    # People import their own conversations (Beeper / Matrix) in Settings ->
    # Messages; each person who starts one gets a Beeper Server (~450 MB), none
    # runs until then. State under /var/lib/openprm/beeper. beeper-server is
    # unfree: it comes from romeo's own pkgs, where channelsConfig.allowUnfree
    # already admits it, and the host downloads it from Beeper itself (never
    # pushed to a public cache). Moved here from tendant in homefirst 7c3a16d.
    beeper.enable = true;

    nginx = {
      enable = true;
      serverName = host;
    };

    # pg_dump nightly onto the vault, where snapshots + borg pick it up.
    backup = {
      enable = true;
      directory = "${dataDirs.level2}/openprm/db-dumps";
    };
  };

  systemd.services.openprm = {
    after = ["ollama.service"];
    wants = ["ollama.service"];
  };

  systemd.services.openprm-backup = {
    # The dump directory is on the vault pool; don't write into an empty
    # mountpoint on the root disk if the timer fires before ZFS has mounted.
    unitConfig.RequiresMountsFor = ["${dataDirs.level2}/openprm/db-dumps"];
    # The server key (generated at /var/lib/openprm/server.key on first start)
    # seals connected accounts' tokens and is NOT in the dumps, and /var/lib is
    # on the root disk, which borg doesn't cover. Keep a copy next to the dumps.
    serviceConfig.ExecStartPost = "${pkgs.coreutils}/bin/install -m 0600 /var/lib/openprm/server.key ${dataDirs.level2}/openprm/db-dumps/server.key";
  };
}
