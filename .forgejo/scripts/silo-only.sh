#!/usr/bin/env bash
# Compare the entire candidate tree to the last deployed tree. Checking only
# HEAD's parent could allow a pending or failed fleet change to ride along.
set -euo pipefail
git diff --quiet "${1:?expected auto-update ref}" HEAD -- . ':(exclude)pkgs/silo/**'
