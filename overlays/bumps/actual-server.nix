# Actual 26.12.0 adds budget-scoped API keys (Settings -> Security -> API
# keys), which the Amazon order exporter extension on sierra authenticates
# with: romeo's server is OpenID-only, so password logins from scripts don't
# work. nixpkgs merged the bump (PR #597259, 2026-12-04), but our lock is
# stuck behind it while the daily flake bump is broken (foreman PR #32).
# Copied from that PR; delete pkgs/actual-server/ along with this file once
# the channel ships it.
{final, ...}: final.callPackage ../../pkgs/actual-server/package.nix {}
