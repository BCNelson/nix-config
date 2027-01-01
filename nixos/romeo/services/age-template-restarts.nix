{ config, lib, ... }:
# Restart services when an age-template they read changes.
#
# agenix-template renders its files during activation, outside any unit, so
# switch-to-configuration never notices when one changes: the service keeps
# the old contents until something else restarts it. That bit the Bifrost
# rollout twice (bifrost, goose and openclaw kept stale virtual keys). This
# hashes, per template, its content (the template text) and the rekeyed .age
# file of every secret it splices in, which is a new store path whenever a
# secret is rotated and rekeyed, into the unit's restartTriggers.
#
# Add a unit here when it reads an age-template through EnvironmentFile or
# LoadCredential.
let
  unitTemplates = {
    bifrost = [ "bifrost-env" ];
    goose = [ "goose-env" ];
    librechat = [ "llm-vk-librechat" ];
    openclaw = [ "openclaw-env" ];
    opengym-api = [ "opengym-env" ];
    opennutrition = [ "opennutrition-env" ];
    tendant = [ "llm-vk-tendant" ];
  };

  secrets = lib.attrValues config.age.secrets;

  templateTrigger =
    name:
    let
      t = config.age-template.files.${name};
      varPaths = lib.attrValues t.vars;
      sources = map (s: toString s.file) (lib.filter (s: lib.elem s.path varPaths) secrets);
    in
    builtins.hashString "sha256" (builtins.toJSON {
      inherit (t) content;
      inherit sources;
    });
in
{
  systemd.services = lib.mapAttrs (_: names: { restartTriggers = map templateTrigger names; }) unitTemplates;
}
