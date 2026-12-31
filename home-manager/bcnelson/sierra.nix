{ pkgs, lib, inputs, ... }:
let
  routingTools = pkgs.kicad-routing-tools;
  # The routing plugin's Python deps have to be on the wrapper's PYTHONPATH,
  # which kicad sets (not prefixes) from pythonPath at build time.
  kicad = pkgs.kicad.overrideAttrs (old: {
    pythonPath = old.pythonPath ++ routingTools.pythonDeps;
  });

  # `bao` aimed at the OpenBao server on romeo (nixos/romeo/services/openbao.nix),
  # over the tailnet. A wrapper rather than a global BAO_ADDR, so a plain `bao`
  # never talks to romeo by accident. `romeo-bao bootstrap` runs the setup
  # script that romeo installs as openbao-bootstrap.
  #
  # The token comes from $XDG_CONFIG_HOME/openbao/token (sierra's own orphan
  # root-policy token, display name "sierra"; the Bitwarden root token never
  # lives on disk here) unless BAO_TOKEN is already set, so a one-off
  # `BAO_TOKEN=... romeo-bao ...` still wins. Like ssh with a private key, it
  # refuses a token file that group or others can read.
  romeoBaoBootstrap = pkgs.writeShellApplication {
    name = "romeo-bao-bootstrap";
    runtimeInputs = [ pkgs.openbao pkgs.jq ];
    text = builtins.readFile ../../nixos/romeo/services/openbao/bootstrap.sh;
  };
  romeoBao = pkgs.writeShellApplication {
    name = "romeo-bao";
    runtimeInputs = [ pkgs.openbao pkgs.coreutils ];
    text = ''
      export BAO_ADDR=https://bao.romeo.b.nel.family
      token_file="''${XDG_CONFIG_HOME:-$HOME/.config}/openbao/token"
      if [ -z "''${BAO_TOKEN:-}" ] && [ -f "$token_file" ]; then
        if [ "$(stat -c %a "$token_file")" != 600 ] && [ "$(stat -c %a "$token_file")" != 400 ]; then
          echo "romeo-bao: $token_file must be private: chmod 600 '$token_file'" >&2
          exit 1
        fi
        BAO_TOKEN=$(cat "$token_file")
        export BAO_TOKEN
      fi
      if [ "''${1:-}" = bootstrap ]; then
        exec ${romeoBaoBootstrap}/bin/romeo-bao-bootstrap
      fi
      exec bao "$@"
    '';
  };
in
{
  imports = [
    ../_mixins/programs/libreOffice.nix
    # ../_mixins/programs/emulator.nix
    # ../_mixins/programs/blender.nix
    ./_mixins/programs/veloren.nix
    ./_mixins/workstation.nix
    ./_mixins/mcp/home-assistant.nix
    ./_mixins/mcp/actual.nix
    ./_mixins/mcp/almanac.nix
    ./_mixins/mcp/tendant.nix
    ./_mixins/3dprinting.nix
    ./_mixins/programs/voxtype.nix
    # Spool replaces Klipper here first (Meta+V, clipboard history).
    ./_mixins/programs/spool.nix
    # Phone/browser access to herdr; served to the tailnet by
    # nixos/sierra/herdr-web-ui.nix.
    ./_mixins/herdr/web-ui.nix
    # herdr desktop app plus herdr-core (`hc`, with the tsnet transport from
    # ./_mixins/herdr/hc.nix, which desktop.nix imports).
    ./_mixins/herdr/desktop.nix
    # Voice calls with the agents here, from the Android app.
    ./_mixins/herdr/voice.nix
  ];

  # Cargo build-dir, sccache and Gradle on the bcachefs pool (nixos/sierra/
  # storage.nix): /home/storage/build keeps data on the SSD (zstd:1, zstd:9
  # in the background), and the sweeper demotes idle workspaces to romeo's
  # tier ("net"). The directory's options were set once by hand:
  #   bcachefs set-file-option --foreground_target=ssd --promote_target=ssd --compression=zstd:1 --background_compression=zstd:9 /home/storage/build
  bcnelson.buildCache.poolDir = "/home/storage/build";

  home.packages = [
    pkgs.android-tools
    pkgs.nixpkgs-review
    # ventoy-full now lives in nixos/sierra/default.nix (needs root)
    pkgs.libation
    pkgs.kobodl # Kobo ebook library downloader + DRM removal (libation, but for Kobo)
    # ABSync: AudioBookshelf -> USB MP3 players / Yoto cards (flake input
    # `absync`). Built against our pkgs rather than the flake's packages output,
    # so it shares FFmpeg etc. with everything else here.
    # Pinned to nixpkgs-last-good (flake.nix): an old crate in its lockfile no
    # longer compiles with today's rustc (const-eval overflow, E0080).
    (inputs.nixpkgs-last-good.legacyPackages.x86_64-linux.callPackage "${inputs.absync}/nix/package.nix" { }) # workaround: absync
    # oscar-rebuild: applies phones/*.nix (androidConfigurations in flake.nix)
    # to a phone over USB, approved on the phone. The udev rules it needs are
    # in nixos/sierra/default.nix.
    inputs.oscar-os.packages.${pkgs.stdenv.hostPlatform.system}.oscar-rebuild
    pkgs.tasks-org # Tasks.org desktop (upstream binary, pkgs/tasks-org.nix)
    pkgs.inkscape
    pkgs.photocraft # Rust image editor with layered PSD support
    pkgs.lightcraft # Rust photo library + raw developer (its companion)
    pkgs.pdfcraft # Rust PDF reader/editor from the same suite
    kicad
    pkgs.spec-kit
    pkgs.pince
    romeoBao
    # Temporarily dropped: freecad-qt6's dep chain (vtk -> pdal -> gdal) is
    # broken and uncached on nixpkgs-unstable. pdal 2.9.3 fails to compile
    # against gdal 3.13.1 (CSLConstList -> char** in gdal/Raster.cpp:704).
    # Re-enable once nixpkgs fixes the chain. See the gdal deselect in
    # overlays/default.nix which is needed for the minimal gdal test.
    # pkgs.freecad-qt6
  ];

  # KiCad's per-user SWIG plugin dir (PCB Editor > Tools > External Plugins).
  xdg.dataFile."kicad/${lib.versions.majorMinor kicad.version}/scripting/plugins/KiCadRoutingTools".source =
    "${routingTools}/share/kicad/scripting/plugins/KiCadRoutingTools";

  programs.mcp.kubernetes.enable = false;

  # Amazon Order Exporter: writes what each Amazon order contained into the
  # notes of the matching Actual Budget transaction. Sierra only, in the
  # Firefox profile used for Amazon; the Actual server URL and the
  # budget-scoped API key are entered in the extension's own settings page,
  # not here. Nix-installed, so firefox.nix's ExtensionSettings also pins it
  # (updates_disabled). See pkgs/amazon-order-exporter.
  programs.firefox.profiles.personal.extensions.packages = [ pkgs.amazon-order-exporter ];
}
