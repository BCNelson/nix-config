{
  config,
  pkgs,
  ...
}:
# openNutrition: food, supplement and body-weight diary at nutrition.nel.family,
# behind authentik SSO. The sister app of openGym (./opengym.nix).
#
# The service, its hardening and its vhost are in modules/nixos/opennutrition.nix;
# this is what is specific to romeo.
let
  dataDirs = config.data.dirs;
  dumpDir = "${dataDirs.level2}/opennutrition/db-dumps";
in {
  # Shared with authentik on whiskey: same rekeyFile on both sides.
  age.secrets.opennutrition-oauth-client-secret = {
    rekeyFile = ../../../secrets/store/shared/opennutrition_auth_client_secret.age;
    generator.script = "alnum";
  };

  age-template.files.opennutrition-env = {
    vars = {
      clientSecret = config.age.secrets.opennutrition-oauth-client-secret.path;
      llmKey = config.age.secrets.llm-key-opennutrition.path;
    };
    content = ''
      OIDC_CLIENT_SECRET=$clientSecret
      OPENAI_COMPAT_API_KEY=sk-bf-$llmKey
    '';
  };

  services.bcnelson.opennutrition = {
    enable = true;
    host = "nutrition.nel.family";
    uploadDir = "${dataDirs.level3}/opennutrition";
    environmentFile = config.age-template.files.opennutrition-env.path;

    oidc = {
      issuer = "https://auth.nel.family/application/o/opennutrition/";
      name = "Authentik";
      adminGroups = ["service_admins"];
    };

    extraEnvironment = {
      # Suggested when someone links the two apps, and the one web origin that
      # may read a nutrition summary (with a token).
      OPENGYM_URL = "https://gym.nel.family";
      # Meal photos, labels and described meals: ChatGPT through the Bifrost
      # gateway (./bifrost.nix, which also holds the monthly spending limit).
      # openNutrition treats this provider as a third party, so each person has
      # to agree in Settings first. Settings saved in the app win over these.
      AI_PROVIDER = "openai-compatible";
      OPENAI_COMPAT_BASE_URL = "http://127.0.0.1:8098/v1";
      OPENAI_COMPAT_MODEL = "gpt-6-sol";
      # Shown on /privacy.
      PRIVACY_OPERATOR = "nel.family";
      PRIVACY_CONTACT = "admin@nel.family";
    };
  };

  ##########################################################################
  # Database dumps (the live cluster is in level2/postgresql, which borg
  # skips; dumps are what it keeps, as for the other apps).
  ##########################################################################
  systemd = {
    tmpfiles.rules = [
      "d ${dataDirs.level2}/opennutrition 0750 postgres postgres - -"
      "d ${dumpDir}                       0750 postgres postgres - -"
    ];
    services.opennutrition-db-backup = {
      description = "Dump the openNutrition postgres DB for backup";
      after = ["postgresql.target" "opennutrition.service"];
      unitConfig.RequiresMountsFor = [dumpDir];
      path = [config.services.postgresql.package pkgs.coreutils pkgs.findutils];
      serviceConfig = {
        Type = "oneshot";
        User = "postgres";
        Group = "postgres";
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        ts="$(date +%Y%m%d-%H%M%S)"
        pg_dump -Fc -Z 9 -f "${dumpDir}/opennutrition-$ts.dump" opennutrition
        ls -1t "${dumpDir}"/opennutrition-*.dump | tail -n +15 | xargs -r rm -f
      '';
    };
    timers.opennutrition-db-backup = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 04:00:00";
        Persistent = true;
      };
    };
  };
}
