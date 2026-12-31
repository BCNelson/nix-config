# Declarative Forgejo: users, organizations, repositories, Actions secrets and
# variables, and runners, reconciled after every activation. Modelled on
# nixpkgs' services.kanidm.provision, minus the patches: kanidm needed them
# because its API could not take caller-chosen secrets, while Forgejo's CLI
# already covers the two places that matters here (the provisioning account's
# token, and runner secrets via `forgejo-cli actions register --secret`).
#
# The options extend nixpkgs' own module, at services.forgejo.provision, the
# way kanidm's sit at services.kanidm.provision. nixpkgs has no such option
# today; if it ever adds one, evaluation fails with "option ... is already
# declared", and this module has to move or give way to upstream's.
#
# forgejo-provision.service runs ./provision.py as the forgejo user once
# forgejo.service is up, again whenever the declared state changes (its
# ExecStart names the state file, so a new state is a changed unit), and again
# after Forgejo restarts (PartOf). Secrets reach it as systemd credentials and
# never enter the Nix store.
#
# Semantics, per kind:
#   users, orgs, repos   created if missing (repos: unless createIfMissing =
#                        false, then skipped); declared fields are kept in sync
#                        (PATCH of only the fields that differ); fields left
#                        out are not managed. Never deleted. A password is
#                        only set when the account is created.
#   org owners           add-only membership of the Owners team.
#   Actions secrets      written every run (values can't be read back).
#   Actions variables    created or updated to match.
#   runners              registered with a shared secret, idempotently.
#   repo collaborators   added, and their permission kept in sync; never
#                        removed (add-only, like org owners).
#   tag protections      per repo, keyed by tag pattern: created if missing,
#                        allowed users/teams kept in sync. Patterns not
#                        declared here (e.g. added in the UI) are left alone.
#   integrations        Authorized Integrations (JWTs from a trusted issuer).
#                        Forgejo 17 has no API for them, so they are written
#                        to the database (sqlite3 only), keyed by issuer and
#                        audience; declared fields and resource repos are kept
#                        in sync.
#   login sources        OpenID Connect sign-in, keyed by name. Also written to
#                        the database (sqlite3 only): there is no API, and the
#                        CLI takes the client secret on its command line.
#                        Never deleted, since accounts hang off them.
#   removal              secrets, variables, runners, integrations and tag protections this module created
#                        are deleted once they leave the config (autoRemove),
#                        tracked in ${stateDir}/nix-provision.json.
#
# Exercised end to end by pkgs/forgejo-provision/nixos-test.nix
# (nix build .#forgejo-provision-test).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.forgejo.provision;
  fcfg = config.services.forgejo;
  inherit (lib) mkEnableOption mkOption mkIf types;

  json = (pkgs.formats.json {}).type;

  # One credential per secret file, named after its path so the name is
  # stable and unique without the caller having to invent one.
  credName = path: "s-" + builtins.substring 0 16 (builtins.hashString "sha256" path);

  actionsOptions = {
    secrets = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {DEPLOY_KEY = "/run/agenix/deploy-key";};
      description = ''
        Actions secrets, name -> path of a file holding the value (read at
        run time, never copied into the store).
      '';
    };
    variables = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {REGISTRY = "git.example.com";};
      description = "Actions variables, name -> value. Values are public.";
    };
  };

  userType = types.submodule {
    options = {
      email = mkOption {type = types.str;};
      fullName = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      admin = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Site admin flag; null leaves it as it is.";
      };
      passwordFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          File holding the initial password, used only when the account is
          created. Null creates it with a random password nobody knows (for
          SSO-only or token-only accounts).
        '';
      };
      mustChangePassword = mkOption {
        type = types.bool;
        default = false;
      };
      settings = mkOption {
        type = json;
        default = {};
        example = {
          restricted = true;
          visibility = "private";
        };
        description = ''
          Extra fields for PATCH /admin/users/{name} (EditUserOption in the
          Forgejo API), kept in sync on every run.
        '';
      };
    };
  };

  orgType = types.submodule {
    options = {
      owners = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Users added to the Owners team (add-only). The provisioning account
          creates the organization and is always an owner.
        '';
      };
      settings = mkOption {
        type = json;
        default = {};
        example = {
          full_name = "Example";
          visibility = "private";
        };
        description = "Fields for PATCH /orgs/{name} (EditOrgOption), kept in sync.";
      };
      actions = actionsOptions;
    };
  };

  repoType = types.submodule {
    options = {
      createIfMissing = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Create the repository when it does not exist. Set to false for a
          repository that is only declared to manage one thing on it (say a
          tag protection): if it is renamed or deleted, the run then skips it
          instead of creating an empty one under the old name.
        '';
      };
      create = mkOption {
        type = json;
        default = {};
        example = {
          private = true;
          auto_init = true;
          default_branch = "main";
        };
        description = ''
          Fields for creating the repository (CreateRepoOption), used once.
        '';
      };
      settings = mkOption {
        type = json;
        default = {};
        example = {
          has_wiki = false;
          default_merge_style = "rebase";
        };
        description = "Fields for PATCH /repos/{owner}/{repo} (EditRepoOption), kept in sync.";
      };
      collaborators = mkOption {
        type = types.attrsOf (types.enum ["read" "write" "admin"]);
        default = {};
        example = {foreman = "write";};
        description = "Collaborators and their permission (add-only; the permission is kept in sync).";
      };
      tagProtections = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            users = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "Users allowed to create, move or delete matching tags.";
            };
            teams = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "Teams (of the owning organization) allowed to as well.";
            };
          };
        });
        default = {};
        example = {"*-v*".users = ["alice"];};
        description = ''
          Protected tag patterns (glob, as in the repository's Tags settings) and
          who may push them. Nobody else can create, move or delete a matching
          tag. Only declared patterns are managed; one this module created is
          removed once it leaves the config (autoRemove).
        '';
      };
      actions = actionsOptions;
    };
  };

  integrationType = types.submodule {
    options = {
      owner = mkOption {
        type = types.str;
        description = "User whose identity (and, within `scopes`, permissions) requests authenticated by this integration get.";
      };
      issuer = mkOption {
        type = types.str;
        example = "https://foreman.example.com";
        description = "The JWT `iss`: an https URL serving .well-known/openid-configuration.";
      };
      audience = mkOption {
        type = types.str;
        description = ''
          The JWT `aud` the issuer must use. The web UI generates one; here it
          is declared, so the issuing side can be configured from the same
          value. Not secret.
        '';
      };
      scopes = mkOption {
        type = types.listOf types.str;
        example = ["write:repository" "write:issue"];
        description = "Access-token scopes the integration may use.";
      };
      repos = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["acme/infra"];
        description = ''Repositories ("owner/name") the integration is limited to; empty allows all the owner's repositories.'';
      };
      claimRules = mkOption {
        type = json;
        default = {rules = [];};
        example = {
          rules = [
            {
              claim = "workflow";
              compare = "in";
              values = ["deploy"];
            }
          ];
        };
        description = "Claim rules (the UI's \"Claim Rules JSON\"): every rule must match the token's claims.";
      };
      description = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
    };
  };

  loginSourceType = types.submodule {
    options = {
      clientId = mkOption {type = types.str;};
      clientSecretFile = mkOption {
        type = types.str;
        description = "File holding the OIDC client secret (read at run time, never copied into the store).";
      };
      discoveryUrl = mkOption {
        type = types.str;
        example = "https://auth.example.com/application/o/forgejo/.well-known/openid-configuration";
        description = "The provider's OpenID Connect discovery document.";
      };
      scopes = mkOption {
        type = types.listOf types.str;
        default = ["email" "profile"];
        description = "Scopes to request besides openid.";
      };
      iconUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Icon for the sign-in button.";
      };
    };
  };

  runnerType = types.submodule {
    options = {
      secretFile = mkOption {
        type = types.str;
        description = ''
          File holding the runner's 40-character hex secret. The same value
          is the runner's token, and its first 16 characters (as raw bytes)
          are the runner's UUID; see ./runner-secret.nix for a generator that
          writes the UUID next to the secret.
        '';
      };
      scope = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "myorg/myrepo";
        description = "{owner}[/{repo}]; null registers a global runner.";
      };
      labels = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = ''
          Labels to record. Null leaves them to the runner, which declares
          its own labels when it connects.
        '';
      };
    };
  };

  secretPaths =
    lib.concatMap (u: lib.optional (u.passwordFile != null) u.passwordFile) (lib.attrValues cfg.users)
    ++ lib.concatMap (x: lib.attrValues x.actions.secrets) (lib.attrValues cfg.orgs ++ lib.attrValues cfg.repos)
    ++ map (s: s.clientSecretFile) (lib.attrValues cfg.loginSources)
    ++ map (r: r.secretFile) (lib.attrValues cfg.runners);

  actionsSpec = a: {
    secrets = lib.mapAttrs (_: credName) a.secrets;
    inherit (a) variables;
  };

  spec = pkgs.writeText "forgejo-provision.json" (builtins.toJSON {
    forgejo = lib.getExe fcfg.package;
    inherit (cfg) apiUrl adminUser adminEmail autoRemove;
    stateFile = "${fcfg.stateDir}/nix-provision.json";
    database = {
      inherit (fcfg.database) type path;
    };
    users =
      lib.mapAttrs (_: u: {
        inherit (u) email fullName admin mustChangePassword settings;
        passwordCredential =
          if u.passwordFile == null
          then null
          else credName u.passwordFile;
      })
      cfg.users;
    orgs =
      lib.mapAttrs (_: o: {
        inherit (o) owners settings;
        actions = actionsSpec o.actions;
      })
      cfg.orgs;
    repos =
      lib.mapAttrs (_: r: {
        inherit (r) createIfMissing create settings collaborators tagProtections;
        actions = actionsSpec r.actions;
      })
      cfg.repos;
    integrations = lib.mapAttrs (_: i: {inherit (i) owner issuer audience scopes repos claimRules description;}) cfg.integrations;
    loginSources =
      lib.mapAttrs (_: s: {
        inherit (s) clientId discoveryUrl scopes iconUrl;
        secretCredential = credName s.clientSecretFile;
      })
      cfg.loginSources;
    runners =
      lib.mapAttrs (_: r: {
        inherit (r) scope labels;
        secretCredential = credName r.secretFile;
      })
      cfg.runners;
  });

  # Forgejo upper-cases these names and reserves the GITEA_/GITHUB_/FORGEJO_
  # prefixes; requiring the stored form keeps the state file's keys equal to
  # what the API returns.
  actionsNames = lib.concatLists (lib.mapAttrsToList
    (owner: x: map (n: {inherit owner n;}) (lib.attrNames x.actions.secrets ++ lib.attrNames x.actions.variables))
    (cfg.orgs // cfg.repos));
  validName = n:
    builtins.match "[A-Z_][A-Z0-9_]*" n != null
    && builtins.match "(GITEA|GITHUB|FORGEJO)_.*" n == null;
in {
  options.services.forgejo.provision = {
    enable = mkEnableOption "declarative provisioning of the local Forgejo instance";

    adminUser = mkOption {
      type = types.str;
      default = "nix-provision";
      description = ''
        Site admin the provisioner acts as. Created with a random password if
        it doesn't exist. Each run mints it a short-lived token through the
        CLI and deletes the token when done.
      '';
    };

    adminEmail = mkOption {
      type = types.str;
      default = "${cfg.adminUser}@noreply.${fcfg.settings.server.DOMAIN or "localhost"}";
      defaultText = lib.literalExpression ''"''${adminUser}@noreply.''${services.forgejo.settings.server.DOMAIN}"'';
      description = "Email for the provisioning account, used only when creating it.";
    };

    apiUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:${toString (fcfg.settings.server.HTTP_PORT or 3000)}";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${services.forgejo.settings.server.HTTP_PORT}"'';
      description = "Where the provisioner reaches Forgejo's HTTP API.";
    };

    autoRemove = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Delete Actions secrets, Actions variables and runners this module
        created once they are no longer declared. Users, organizations and
        repositories are never deleted.
      '';
    };

    users = mkOption {
      type = types.attrsOf userType;
      default = {};
    };
    orgs = mkOption {
      type = types.attrsOf orgType;
      default = {};
    };
    repos = mkOption {
      type = types.attrsOf repoType;
      default = {};
      description = ''Repositories keyed by "owner/name"; the owner may be a user or an organization.'';
    };
    runners = mkOption {
      type = types.attrsOf runnerType;
      default = {};
      description = "Actions runners keyed by name.";
    };
    integrations = mkOption {
      type = types.attrsOf integrationType;
      default = {};
      description = "Authorized Integrations keyed by name (sqlite3 databases only; see the header).";
    };
    loginSources = mkOption {
      type = types.attrsOf loginSourceType;
      default = {};
      description = ''
        OpenID Connect login sources keyed by name (sqlite3 databases only).
        The name is part of the redirect URI, <ROOT_URL>user/oauth2/<name>/callback.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions =
      [
        {
          assertion = fcfg.enable;
          message = "services.forgejo.provision needs services.forgejo.enable.";
        }
      ]
      ++ lib.optional (cfg.integrations != {} || cfg.loginSources != {}) {
        assertion = fcfg.database.type == "sqlite3";
        message = "services.forgejo.provision.integrations and .loginSources write to Forgejo's database directly and support only sqlite3.";
      }
      ++ map (name: {
        assertion = builtins.match "[^/]+/[^/]+" name != null;
        message = ''services.forgejo.provision.repos."${name}": keys are "owner/name".'';
      }) (lib.attrNames cfg.repos)
      ++ map (x: {
        assertion = validName x.n;
        message = ''services.forgejo.provision: Actions name "${x.n}" on "${x.owner}" must match [A-Z_][A-Z0-9_]* and not start with GITEA_, GITHUB_ or FORGEJO_.'';
      })
      actionsNames;

    systemd.services.forgejo-provision = {
      description = "Reconcile Forgejo with the declared users, orgs, repos and runners";
      after = ["forgejo.service"];
      requires = ["forgejo.service"];
      partOf = ["forgejo.service"];
      wantedBy = ["multi-user.target"];

      # What forgejo-dump uses: the CLI finds app.ini and the database
      # through these.
      environment = {
        USER = fcfg.user;
        HOME = fcfg.stateDir;
        FORGEJO_WORK_DIR = fcfg.stateDir;
        FORGEJO_CUSTOM = fcfg.customDir;
      };

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = fcfg.user;
        Group = fcfg.group;
        ExecStart = "${pkgs.python3}/bin/python3 ${./provision.py} ${spec}";
        # Read as root before dropping to the forgejo user, so agenix
        # secrets can stay root-owned.
        LoadCredential = map (p: "${credName p}:${p}") (lib.unique secretPaths);
        UMask = "0077";
        # The CLI writes to the database and logs under the state dir.
        ProtectSystem = "strict";
        ReadWritePaths = lib.unique [fcfg.stateDir fcfg.customDir];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
    };
  };
}
