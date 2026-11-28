# agenix-rekey generator for a Forgejo runner secret, for
# services.forgejo.provision.runners.<name>.secretFile on the Forgejo
# host and services.forgejo-runner...server.connections.<name>.token_url on the
# runner host (same rekeyFile on both, so the two can't drift).
#
# `forgejo-cli actions register --secret` takes 40 hex characters. The whole
# string is the runner's token, and Forgejo derives the runner's UUID from the
# first 16 characters read as raw bytes (models/actions/forgejo.go). The
# runner config needs that UUID in the clear, so the generator writes it next
# to the .age file as <name>.pub, which is committed and read at evaluation
# time. It names the runner; the remaining 24 hex characters (96 bits) stay
# secret.
#
# Usage:
#   age.secrets.forgejo-runner-x = {
#     rekeyFile = .../secrets/store/shared/forgejo_runner_x.age;
#     generator.script = import .../modules/nixos/forgejoProvision/runner-secret.nix;
#   };
#   uuid = lib.removeSuffix "\n" (builtins.readFile .../forgejo_runner_x.pub);
{
  pkgs,
  lib,
  file,
  ...
}: ''
  secret=$(${pkgs.openssl}/bin/openssl rand -hex 20)
  ${pkgs.python3}/bin/python3 -c 'import sys, uuid; print(uuid.UUID(bytes=sys.argv[1][:16].encode()))' "$secret" \
    > ${lib.escapeShellArg (lib.removeSuffix ".age" file + ".pub")}
  printf '%s' "$secret"
''
