# The Forgejo Authorized Integration foreman authenticates through, shared by
# both ends so they can't drift:
#   whiskey (nixos/whiskey/services/forgejo.nix) declares it with
#     services.forgejo.provision.integrations.foreman
#   romeo (nixos/romeo/services/foreman.nix) signs JWTs for it with
#     services.bcnelson.foreman.connections.forgejo.audience
# The audience is an identifier, not a secret: only foreman's signing key can
# produce a token Forgejo accepts.
{
  issuer = "https://foreman.h.b.nel.family";
  audience = "foreman:git.bcnelson.dev";
  url = "https://git.bcnelson.dev";
  user = "foreman";
  # Workflows (the JWT `workflow` claim) allowed to act as the bot.
  workflows = ["forge-smoke" "flake-bump-fix" "silo-bump-fix" "opennutrition-bump-fix" "obsolete-bumps" "alert-triage" "deploy-failure-triage" "issue-fix" "pr-watch" "issue-followup" "workaround-cleanup"];
  # Repositories the integration may touch.
  repos = ["bcnelson/nix-config" "foreman/sandbox"];
}
