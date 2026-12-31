#!/usr/bin/env bash
# Romeo is the only Silo server. CI and Foreman both use shallow clones.
set -euo pipefail
nix build --no-link "path:$PWD#silo-server"
nix build --dry-run --show-trace "path:$PWD#nixosConfigurations.romeo-2.config.system.build.toplevel"
