# Custom packages, that can be defined similarly to ones from nixpkgs
# You can build them using 'nix build .#example'
pkgs: rec {
  # example = pkgs.callPackage ./example { };
  fork-init = pkgs.callPackage ./fork-init { };
  mdns-reflector = pkgs.callPackage ./mdns-reflector.nix { };
  install-system = pkgs.callPackage ./install-system { };
  kobodl = pkgs.callPackage ./kobodl.nix { };
  amazon-order-exporter = pkgs.callPackage ./amazon-order-exporter { };
  kicad-routing-tools = pkgs.callPackage ./kicad-routing-tools { };
  dolphin-shred = pkgs.callPackage ./dolphin-shred.nix { };
  mb4-extractor = pkgs.callPackage ./m4b-extractor { };
  opendeck = pkgs.callPackage ./opendeck.nix { };
  openhuman = pkgs.callPackage ./openhuman.nix { };
  age-bitwarden-sync = pkgs.callPackage ./age-bitwarden-sync { };
  config-merge = pkgs.callPackage ./config-merge { };
  mcpproxy = pkgs.callPackage ./mcpproxy { };
  ssh-mcp = pkgs.callPackage ./ssh-mcp { };
  tendant-mcp = pkgs.callPackage ./tendant-mcp { };
  actual-mcp = pkgs.callPackage ./actual-mcp { };
  sidetail = pkgs.callPackage ./sidetail { };
  nixcfg-mcp = pkgs.callPackage ./nixcfg-mcp { };
  devenv-mcp = pkgs.callPackage ./devenv-mcp { };
  spool = pkgs.callPackage ./spool { };
  spool-picker = pkgs.callPackage ./spool/picker.nix { };
  spool-test = pkgs.callPackage ./spool/nixos-test.nix {
    inherit spool;
  };
  foreman = pkgs.callPackage ./foreman { };
  almanac = pkgs.callPackage ./almanac { };
  almanac-test = pkgs.callPackage ./almanac/nixos-test.nix {
    inherit almanac;
  };
  foreman-test = pkgs.callPackage ./foreman/nixos-test.nix {
    inherit foreman;
  };
  foreman-forgejo-test = pkgs.callPackage ./foreman/forgejo-e2e-test.nix {
    inherit foreman;
  };
  forgejo-provision-test = pkgs.callPackage ./forgejo-provision/nixos-test.nix { };
  fam = pkgs.callPackage ./fam { };
  fam-cli-dist = pkgs.callPackage ./fam/cli-dist.nix { inherit fam; };
  family-cluster-test = pkgs.callPackage ../modules/nixos/familyCluster/nixos-test.nix {
    inherit fam;
  };
  family-runners-test = pkgs.callPackage ../modules/nixos/familyCluster/runners-test.nix {
    inherit fam;
  };
  gamestream-agent = pkgs.callPackage ./gamestream-agent { };
  gamestream-agent-test = pkgs.callPackage ./gamestream-agent/nixos-test.nix {
    inherit gamestream-agent;
  };
  kwin-adaptive-workspaces = pkgs.callPackage ./kwin-adaptive-workspaces { };
  spec-kit = pkgs.callPackage ./spec-kit.nix { };
  pince = pkgs.callPackage ./pince { };
  steamlink = pkgs.callPackage ./steamlink/package.nix { };
  distrobox-bazel = pkgs.callPackage ./distrobox-bazel.nix { };
  nix-store-selinux = pkgs.callPackage ./nix-store-selinux.nix { };
  robocode = pkgs.callPackage ./robocode.nix { };
  don = pkgs.callPackage ./don { };
  cli-proxy-api = pkgs.callPackage ./cli-proxy-api { };
  cockroachdb = pkgs.callPackage ./cockroachdb.nix { };
  upwindctl = pkgs.callPackage ./upwindctl.nix { };
  glab-shim = pkgs.callPackage ./glab-shim { };
  herdr-mirror = pkgs.callPackage ./herdr-mirror { };
  herdr-web-ui = pkgs.callPackage ./herdr-web-ui { };
  herdr-busybar = pkgs.callPackage ./herdr-busybar { };
  lowprio = pkgs.callPackage ./lowprio { };
  goose = pkgs.callPackage ./goose.nix { };
  goose-desktop = pkgs.callPackage ./goose-desktop.nix { };
  grok-bot = pkgs.callPackage ./grok-bot.nix { };
  tasks-org = pkgs.callPackage ./tasks-org.nix { };
  # Deliberately not named `code-cursor`: that attribute must stay the nixpkgs
  # one so ../overlays/default.nix can compare the two versions and pick the
  # newer. See ./code-cursor/default.nix.
  cursor = pkgs.callPackage ./code-cursor { };
  openclaw = pkgs.callPackage ./openclaw.nix { };
  inherit (pkgs.callPackage ./opennutrition { }) opennutrition opennutrition-foods;
  # Not `silo`: that nixpkgs attribute is an unrelated MinIO fork.
  inherit (pkgs.callPackage ./silo { }) silo-server silo-ffmpeg;
  holyarrs = pkgs.callPackage ./holyarrs/package.nix { };
  silo-requests-holyarrs = pkgs.callPackage ./silo-holyarrs { };
  silo-requests-holyarrs-test = pkgs.callPackage ./silo-holyarrs/nixos-test.nix {
    inherit holyarrs silo-server silo-requests-holyarrs;
  };
  recast = pkgs.callPackage ./recast { };
  recast-test = pkgs.callPackage ./recast/nixos-test.nix { inherit recast; };
  opennutrition-test = pkgs.callPackage ./opennutrition/nixos-test.nix { inherit opennutrition; };
  # openGym itself is nixpkgs' package (../overlays/bumps/opengym.nix until the
  # channel has it). `pkgs` here may lack our overlays, hence the fallback.
  opengym-test = pkgs.callPackage ./opengym/nixos-test.nix {
    opengym = pkgs.opengym or (pkgs.callPackage ./opengym/package.nix { });
  };
}
