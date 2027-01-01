#!/usr/bin/env bash
# The gate for an unattended openNutrition update. romeo's CI has no KVM, so the
# VM test can't run there; upstream's test suite, with the tests oidc.patch adds
# for single sign-on, stands in for it. CI and Foreman both use shallow clones.
set -euo pipefail
nix build --no-link -L "path:$PWD#opennutrition" "path:$PWD#opennutrition.unitTests"
nix build --dry-run --show-trace "path:$PWD#nixosConfigurations.romeo-2.config.system.build.toplevel"
