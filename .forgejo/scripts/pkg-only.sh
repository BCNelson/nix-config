#!/usr/bin/env bash
# Usage: pkg-only.sh <auto-update ref> <package directory>
# Compare the entire candidate tree to the last deployed tree. Checking only
# HEAD's parent could allow a pending or failed fleet change to ride along.
set -euo pipefail
git diff --quiet "${1:?expected auto-update ref}" HEAD -- . ":(exclude)${2:?expected package directory}/**"
