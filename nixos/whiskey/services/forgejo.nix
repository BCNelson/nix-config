{ config, lib, pkgs, ... }:
let
  foremanForge = import ../../romeo/services/foreman/forge.nix;
  # The family cluster on romeo (docs/family-cluster.md): famd signs these
  # members' Forgejo JWTs as this issuer.
  famTenants = import ../../romeo/services/family-cluster/tenants.nix;
  famIssuer = "https://fam.apps.nel.family";
  famMembers = lib.unique (lib.concatMap (t: t.members) (lib.attrValues famTenants));
  forgejo = config.services.forgejo;
  backupDir = "/data/level3/forgejo";
in
{
  age.secrets.cloudflare_dns_api_token.rekeyFile = ../../../secrets/store/cloudflare_dns_api_token.age;

  age-template.files."cloudflare-acme-env" = {
    vars.token = config.age.secrets.cloudflare_dns_api_token.path;
    content = "CF_DNS_API_TOKEN=$token";
  };

  security.acme.certs."git.bcnelson.dev" = {
    dnsProvider = "cloudflare";
    environmentFile = config.age-template.files."cloudflare-acme-env".path;
  };
  services.nginx = {
    enable = true;
    # The Meta-crawler block below turns logging off inside an `if` in a
    # location, which gixy 0.13 rejects (if_is_evil). An `if` that only sets
    # access_log and returns is one of the safe uses.
    checkConfig.skips = [ "if_is_evil" ];
    virtualHosts = {
      "git.bcnelson.dev" = {
        forceSSL = true;
        enableACME = true;
        acmeRoot = null;
        extraConfig = ''
          client_max_body_size 512M;
        '';
        locations = {
          "/" = {
            proxyPass = "http://localhost:3000";
            # Meta's link-preview crawler made ~200k requests a day (73% of all
            # traffic), walking src/commits/raw/blame for every commit. It
            # ignores robots.txt, so turn it away here. It still sends a
            # browser User-Agent, but appends its docs URL, which is what this
            # matches. Unlogged: those lines were most of the 450MB/week
            # access.log.
            extraConfig = ''
              if ($http_user_agent ~* "facebookexternalhit|developers\.facebook\.com/docs/sharing") {
                access_log off;
                return 403;
              }
            '';
          };
          # Every runner long-polls FetchTask; ~55k unlogged lines a day.
          "/api/actions/runner.v1.RunnerService/" = {
            proxyPass = "http://localhost:3000";
            extraConfig = ''
              access_log off;
            '';
          };
        };
      };
    };
  };

  services.forgejo = {
    enable = true;
    # The module defaults to pkgs.forgejo-lts, which tracks the LTS line (15.x)
    # and is a whole major behind. Ride latest stable instead; note that means a
    # major upgrade every quarter, and that Forgejo refuses to start against a
    # database migrated by a newer binary -- a major bump cannot be rolled back
    # with a NixOS generation, only restored from the dump below.
    package = pkgs.forgejo;
    # Enable support for Git Large File Storage
    lfs.enable = true;
    settings = {
      server = {
        DOMAIN = "git.bcnelson.dev";
        # You need to specify this to remove the port from URLs in the web UI.
        ROOT_URL = "https://git.bcnelson.dev/";
        HTTP_PORT = 3000;

        # Git over SSH shares port 22 with the host sshd (Forgejo's default:
        # START_SSH_SERVER stays false). sshd authenticates the `forgejo` user
        # against ~forgejo/.ssh/authorized_keys, which Forgejo rewrites whenever a
        # user adds a key; each entry carries a forced `forgejo serv key-N`
        # command that identifies the pusher. Admin logins are ordinary sshd
        # accounts on the same port.
        #
        # This coexists with Tailscale SSH (`tailscale up --ssh` in
        # roles/tailscale.nix) because tailscaled only intercepts port 22 on the
        # TAILNET address. git.bcnelson.dev resolves to the PUBLIC address, so git
        # traffic reaches the real sshd and never meets the interception —
        # including from machines that are themselves on the tailnet.
        #
        # The one combination that cannot work is addressing Forgejo over the
        # tailnet directly (ssh://forgejo@whiskey-1/... or the 100.x address):
        # Tailscale SSH authenticates by tailnet identity and runs the command
        # itself, so the `forgejo serv key-N` forced command never fires and
        # Forgejo cannot tell who is pushing. Always clone via the domain.
        #
        # Clone URLs are ssh://forgejo@git.bcnelson.dev/<owner>/<repo>.git
      };
      # You can temporarily allow registration to create an admin user.
      # This closes the sign-up forms only: a first sign-in through authentik
      # still creates an account (oauth2_client below), and authentik decides
      # who gets that far (authentik/blueprints/forgejo.yaml).
      service.DISABLE_REGISTRATION = true;
      # Only site admins create organizations: tenants' come from
      # provision.orgs below, and nobody can take a future tenant's name.
      admin.DISABLE_REGULAR_ORG_CREATION = true;
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        # The family cluster relies on Forgejo usernames being authentik's.
        USERNAME = "preferred_username";
        # An existing account with the same name or email is linked only after
        # its owner enters its password. Never "auto": people pick their own
        # authentik username when they enroll, so picking `nix-provision`
        # would hand them that site admin account.
        ACCOUNT_LINKING = "login";
      };
      # Add support for actions, based on act: https://github.com/nektos/act
      actions = {
        ENABLED = true;
        DEFAULT_ACTIONS_URL = "github";
        # Lifetime of the JWTs workflows fetch from $ACTIONS_ID_TOKEN_REQUEST_URL
        # when they set `enable-openid-connect: true`. Jobs running longer than
        # this must re-fetch; keep it short since the JWT grants API access.
        ID_TOKEN_EXPIRATION_TIME = "1h";
      };
      # Authorized Integrations (16.0+): Forgejo validates externally-signed
      # JWTs against per-user claim rules instead of long-lived access tokens.
      # These are the instance-wide policy knobs for the HTTP client Forgejo
      # uses to fetch an issuer's .well-known/openid-configuration and JWKS.
      # The integration records themselves are per-user and have no API, so
      # they are created out-of-band (web UI, or `forgejo admin user
      # create-authorized-integration`) -- not declared here.
      authorized_integration = {
        # Only reachable issuers are external hosts. Our own runners use the
        # internal issuer (urn:forgejo:authorized-integrations:actions), which
        # skips key fetching entirely, so nothing here needs loopback/RFC1918
        # access -- and denying it keeps a hostile integration from being
        # pointed at whiskey's other services for SSRF.
        ALLOW_LOCALNETWORKS = false;
        # The only issuer whose keys Forgejo fetches is foreman, which whiskey
        # reaches at romeo's tailnet address (networking.hosts in
        # ../default.nix). Forgejo counts 100.64.0.0/10 as a local network, so
        # name the host instead: an allow-list replaces the default
        # "any external host", which also stops a new integration from
        # pointing Forgejo anywhere else.
        # fam.apps.nel.family is famd (the family cluster), reached over the
        # internet like any app there.
        ALLOWED_DOMAINS = "foreman.h.b.nel.family,fam.apps.nel.family";
        REQUEST_TIMEOUT = "10s";
        CACHE_TTL = "10m";
      };
      # Crawlers (Meta's 2a03:2880::/32 fleet and friends) walk every commit's
      # archive/<sha>.bundle link; each hit makes Forgejo build a ~12MB bundle
      # into data/repo-archive, which churned ~5GB a day on whiskey's root disk.
      # Nothing of ours fetches source archives (hosts and CI clone over git).
      repository.DISABLE_DOWNLOAD_SOURCE_ARCHIVES = true;
    };
    # Declarative users/orgs/repos/runners/integrations
    # (modules/nixos/forgejoProvision). Anything not declared here is left
    # alone, so this can grow one object at a time; existing objects can be
    # declared too and are then kept in sync.
    provision = {
      enable = true;
      # The name is in the redirect URI authentik allows.
      loginSources.authentik = {
        clientId = "forgejo";
        clientSecretFile = config.age.secrets.forgejo-oauth-client-secret.path;
        discoveryUrl = "https://auth.nel.family/application/o/forgejo/.well-known/openid-configuration";
      };
      # romeo's main runner (nixos/romeo/services/forgejo-runner.nix), one
      # registration per owner whose repos may use it. Never global: its jobs
      # can mount romeo's /nix, and with SSO above, anyone who may sign in can
      # create a repository with a workflow in it. Another owner needs another
      # registration here and connection there.
      runners.romeo = {
        secretFile = config.age.secrets.forgejo-runner-romeo.path;
        scope = "bcnelson";
      };
      runners.romeo-home-first = {
        secretFile = config.age.secrets.forgejo-runner-romeo-home-first.path;
        scope = "home-first";
      };
      # The family cluster's runner (modules/nixos/familyCluster/runner.nix):
      # label `family`, a locked-down box whose jobs can only fetch the
      # commit and hand it to famd. Global, since Forgejo can't scope one
      # runner to several organizations; famd only deploys tenants' repos.
      runners.family.secretFile = config.age.secrets.forgejo-runner-family.path;
      # Tenants' general CI (label `family-ubuntu`), global for the same
      # reason and just as isolated.
      runners.family-jobs.secretFile = config.age.secrets.forgejo-runner-family-jobs.path;

      # One organization per family cluster tenant; its members own it. They
      # make repositories there with `fam new` (or the web UI).
      orgs = lib.mapAttrs (_: t: {
        owners = t.members;
        settings = {
          inherit (t) description;
          visibility = "private";
        };
      }) famTenants;

      # foreman (romeo) acts as this bot through an Authorized Integration: it
      # signs a short-lived JWT per step, and no token is stored anywhere.
      users.${foremanForge.user} = {
        email = "foreman@noreply.git.bcnelson.dev";
        fullName = "foreman";
      };
      repos = {
        # Scratch repository for foreman's live forge smoke test.
        "foreman/sandbox".create = {
          auto_init = true;
          default_branch = "main";
          description = "foreman forge smoke tests";
        };
        "bcnelson/nix-config" = {
          collaborators.${foremanForge.user} = "write";
          # foreman's alert-triage and deploy-failure-triage keep one issue
          # per alert / failing host here (public, like the repo), and
          # issue-fix proposes fixes as PRs the owner approves here. PRs run
          # check-hosts in CI but never advance auto-update (main only).
          settings = {
            has_issues = true;
            has_pull_requests = true;
          };
        };
        # Release tags (<app>-v<date>) are what OpenBao lets sign an app's
        # release (nixos/romeo/services/openbao/bootstrap.sh, role apk-<app>),
        # so only the owner may push them. Nothing else on the repo is managed.
        "bcnelson/oscar-os" = {
          createIfMissing = false;
          tagProtections."*-v*".users = ["bcnelson"];
        };
        # Board games server + wasm web client, deployed on romeo as the
        # boardgames flake input (nixos/romeo/services/boardgames.nix).
        # Public, because CI and every host fetch flake inputs without
        # credentials. Created empty: its history is pushed from the
        # existing local repo.
        "bcnelson/boardgames".create = {
          default_branch = "main";
          description = "Board games: Rust server and wasm web client";
          private = false;
        };
        # Into the Fray (Rust server, wasm web client and mini-game plugins),
        # deployed on romeo as the intoTheFray flake input. Public, because CI
        # and every host fetch flake inputs without credentials. Created
        # empty: its history is pushed from the existing local repo.
        # `settings.private` keeps it public afterwards too.
        "bcnelson/intoTheFray" = {
          create = {
            default_branch = "main";
            description = "Into the Fray: conquest game with pluggable mini-game battles";
            private = false;
          };
          settings.private = false;
        };
        # Firefox extension that writes what each Amazon order bought into
        # the matching Actual Budget transactions' notes; installed on sierra
        # from its releases (pkgs/amazon-order-exporter). Public, because
        # every host fetching that XPI does so without credentials. A v* tag
        # makes CI spend the AMO signing credentials, so only the owner may
        # push one.
        "bcnelson/AmazonExporter" = {
          create = {
            default_branch = "main";
            description = "Amazon order history -> Actual Budget transaction notes (Firefox extension)";
            private = false;
          };
          settings.has_actions = true;
          tagProtections."v*".users = ["bcnelson"];
          # addons.mozilla.org API credentials (JWT issuer + secret) the
          # release job signs with: https://addons.mozilla.org/developers/addon/api/key/
          actions.secrets = {
            AMO_JWT_ISSUER = config.age.secrets.amo-jwt-issuer.path;
            AMO_JWT_SECRET = config.age.secrets.amo-jwt-secret.path;
          };
        };
      };
      # famd mints an hour-long JWT for a signed-in family member (the fam
      # CLI's git credentials, and its repository creation), audience
      # <forgejo>/fam/<user>: each member's integration accepts only their
      # own (pkgs/fam/internal/portal/api.go).
      integrations = lib.mkMerge [
        (lib.genAttrs' famMembers (user:
        lib.nameValuePair "fam-${user}" {
          owner = user;
          issuer = famIssuer;
          audience = "https://git.bcnelson.dev/fam/${user}";
          scopes = ["write:repository" "write:organization" "read:user"];
          claimRules.rules = [
            {
              claim = "sub";
              compare = "in";
              values = [user];
            }
          ];
          description = "fam CLI (famd on romeo) for ${user}";
        }))
        {foreman = {
        owner = foremanForge.user;
        inherit (foremanForge) issuer audience repos;
        scopes = ["write:repository" "write:issue"];
        claimRules.rules = [
          {
            claim = "workflow";
            compare = "in";
            values = foremanForge.workflows;
          }
        ];
        description = "foreman workflows (nixos/romeo/services/foreman/forge.nix)";
      };}
      ];
    };
  };

  # romeo's runner secret, registered by services.forgejo.provision below:
  # same rekeyFile as nixos/romeo/services/forgejo-runner.nix.
  age.secrets.forgejo-runner-romeo = {
    rekeyFile = ../../../secrets/store/shared/forgejo_runner_romeo.age;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  age.secrets.forgejo-runner-romeo-home-first = {
    rekeyFile = ../../../secrets/store/shared/forgejo_runner_romeo_home_first.age;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  # The family cluster runner's secret (nixos/romeo/services/forgejo-runner.nix),
  # registered above.
  age.secrets.forgejo-runner-family = {
    rekeyFile = ../../../secrets/store/shared/forgejo_runner_family.age;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  age.secrets.forgejo-runner-family-jobs = {
    rekeyFile = ../../../secrets/store/shared/forgejo_runner_family_jobs.age;
    generator.script = import ../../../modules/nixos/forgejoProvision/runner-secret.nix;
  };

  # Hand-entered (agenix edit), from AMO's API key page; read as root by
  # forgejo-provision's LoadCredential, so they stay root-owned. Rotate there
  # and re-enter both here.
  age.secrets.amo-jwt-issuer.rekeyFile = ../../../secrets/store/whiskey/amo_jwt_issuer.age;
  age.secrets.amo-jwt-secret.rekeyFile = ../../../secrets/store/whiskey/amo_jwt_secret.age;

  # Keep three days locally. Borg ships level3 off-site every six hours.
  systemd.tmpfiles.rules = [
    "d ${backupDir} 0750 ${forgejo.user} ${forgejo.group} 3d -"
    "z ${backupDir} 0750 ${forgejo.user} ${forgejo.group} - -"
  ];

  systemd.services.forgejo-dump = {
    description = "Back up Forgejo";
    startAt = "04:31";
    after = [ "forgejo.service" "systemd-tmpfiles-setup.service" ];
    unitConfig.RequiresMountsFor = backupDir;
    environment = {
      USER = forgejo.user;
      HOME = forgejo.stateDir;
      FORGEJO_WORK_DIR = forgejo.stateDir;
      FORGEJO_CUSTOM = forgejo.customDir;
    };
    serviceConfig = {
      Type = "oneshot";
      User = forgejo.user;
      Group = forgejo.group;
      WorkingDirectory = backupDir;
      UMask = "0077";
      # The cache contains regenerable downloads that made dumps several GB larger.
      ExecStart = "${lib.getExe forgejo.package} dump --type tar.zst --skip-repo-archives";
    };
  };
}
