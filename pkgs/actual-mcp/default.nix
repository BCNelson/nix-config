{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  fetchpatch,
  nodejs_24,
  python3,
}:
# MCP server for Actual Budget (s-stefanov/actual-mcp), consumed by
# home-manager/bcnelson/_mixins/mcp/actual.nix.
#
# Built here rather than run with `npx` because the published release pins
# @actual-app/api to exactly 26.10.0 while romeo runs actual-server 26.12.0
# (overlays/bumps/actual-server.nix). The API client is a full copy of Actual's
# core and refuses a budget carrying migrations it doesn't know: 26.12 added
# dashboard_page_sort_order, and the web app applies it on first open. The
# patch is upstream's own Renovate PR moving the client to 26.12.0; drop it
# once a release includes it (https://github.com/s-stefanov/actual-mcp/pull/272).
buildNpmPackage (finalAttrs: {
  pname = "actual-mcp";
  version = "1.15.1";

  src = fetchFromGitHub {
    owner = "s-stefanov";
    repo = "actual-mcp";
    tag = "v${finalAttrs.version}";
    hash = "sha256-XaeTujmniebaFK0Xm5jnBLSVvBFDBzBYZnJ88KRou1Y=";
  };

  patches = [
    (fetchpatch {
      name = "actual-api-26.12.0.patch";
      url = "https://github.com/s-stefanov/actual-mcp/commit/1fdbd1ecaaac8878cb00c3c3699465884c4abf81.patch";
      hash = "sha256-ipFz09r+gMyRjNILXZhPVAPEtcA/7r/E2HYcEKkK5ZI=";
    })
    # The bump above doesn't type-check (that PR's CI is red): the source still
    # types rules with @actual-app/core 26.10's RuleEntity, which no longer
    # matches the 26.12 client's, and runBankSync now returns a result. Types
    # only; runtime behaviour is the 26.12 client's either way.
    ./api-26.12-types.patch
    # Schedule, note and budget-template tools from upstream PR #281
    # (https://github.com/s-stefanov/actual-mcp/pull/281), without its
    # preference and reconcile tools. Local changes on top:
    #  - RecurConfig `patterns` (e.g. the 1st and 15th, or the last day of the
    #    month), which that PR's schedule schema leaves out;
    #  - template warnings (e.g. insufficient funds) reported as `warnings`
    #    rather than as errors on a successful apply;
    #  - apply-budget-templates reports per-category before/after amounts;
    #  - apply-budget-cleanup, the UI's end-of-month cleanup (#cleanup lines),
    #    which the PR doesn't have at all;
    #  - tags (not in the PR either): custom reports grouped by Tag
    #    (Actual >= 26.11; `tagScope`, or `tagNames` resolved to ids, plus the
    #    combinations the web UI can't draw rejected up front), a get-tags
    #    tool, and notes / tags / tagPrefix filters on get-transactions with a
    #    total that counts only the tagged lines of a split. This is how
    #    reimbursements are tracked: one #reimbursement/<who> tag per person;
    #  - sync-budget: sync now regardless of ACTUAL_SYNC_TTL_MS, checking that
    #    no local change is newer than the last completed sync (api.sync()
    #    "succeeds" without sending anything when syncing is offline), and
    #    `redownload` to replace the local copy, refused while anything is
    #    unsent. A failed background sync used to go to stderr only; it is now
    #    kept and appended as a WARNING to every tool result until a sync
    #    succeeds (2026-12-21: writes sat unsent for 6 hours unnoticed);
    #  - the API key is set again before every operation and sync: after any
    #    401 "token-not-found" loot-core deletes its stored token, and a sync
    #    whose merkle trees disagree calls upload-user-file, which refuses API
    #    keys, so one such sync left the process unable to sync at all.
    # Drop it once a release ships these tools.
    ./automation-tools.patch
  ];

  npmDepsHash = "sha256-I6+NsZWcLtpne7WyvbQcxxmR0jh9EV+bZ9v28zItBQE=";

  nodejs = nodejs_24;

  # better-sqlite3 (pulled in by @actual-app/api) compiles a native addon.
  nativeBuildInputs = [ python3 ];

  meta = {
    description = "MCP server for Actual Budget";
    homepage = "https://github.com/s-stefanov/actual-mcp";
    license = lib.licenses.mit;
    mainProgram = "actual-mcp";
    platforms = lib.platforms.linux;
  };
})
