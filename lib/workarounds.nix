# Temporary workarounds for nixpkgs breakage, and how to tell when each one is
# no longer needed. foreman's workaround-cleanup workflow
# (nixos/romeo/services/foreman/workflows/workaround-cleanup.yaml) evaluates
# this daily, after the flake bump, and opens (and auto-merges) a PR removing
# the ones that have become obsolete.
#
# Every workaround is marked in the code with a `# workaround: <id>` comment
# on the lines it adds; `undo` says what removing it means.
#
# `probe` is the thing the workaround avoids, built the way nixpkgs would
# build it (plain nixpkgs-unstable, none of our overlays), so its output path
# is the one Hydra builds. `check`:
#   "cache"  obsolete once cache.nixos.org has probe's output (Hydra built it)
#   "build"  obsolete once probe builds here (for things Hydra never builds)
#
# Adding one: give it an id, mark the code, add an entry. When the last entry
# that uses inputs.nixpkgs-last-good goes, delete that input from flake.nix too.
{ inputs }:
let
  pkgs = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
in
{
  ollama-vulkan = {
    description = "ollama-vulkan pinned to nixpkgs-last-good: llama.cpp's Vulkan backend fetches shaderc inside the build sandbox (nixpkgs PR 606755).";
    files = [ "nixos/sierra/ollama.nix" "nixos/romeo/services/ollama.nix" ];
    undo = "Set services.ollama.package back to pkgs.ollama-vulkan (take pkgs as a module argument again) and drop the pin comment.";
    check = "cache";
    probe = pkgs.ollama-vulkan;
  };

  whisper-cpp-vulkan = {
    description = "herdr-voice's whisper.package pinned to nixpkgs-last-good, for the same llama.cpp/shaderc break as ollama-vulkan.";
    files = [ "home-manager/bcnelson/_mixins/herdr/voice.nix" ];
    undo = "Delete the whisper.package line (the module's default is pkgs.whisper-cpp-vulkan) and its comment; drop the now-unused inputs argument.";
    check = "cache";
    probe = pkgs.whisper-cpp-vulkan;
  };

  absync = {
    description = "absync built from nixpkgs-last-good: an old crate in its Cargo.lock fails const-eval (E0080) on the newer rustc.";
    files = [ "home-manager/bcnelson/sierra.nix" ];
    undo = "Build it with pkgs.callPackage again instead of inputs.nixpkgs-last-good.legacyPackages.x86_64-linux.callPackage, and drop the pin comment.";
    check = "build";
    probe = pkgs.callPackage "${inputs.absync}/nix/package.nix" { };
  };

  devenv-libgit2 = {
    description = "devenv's nix built against libgit2 1.x; nix 2.35's fetchers don't compile against libgit2 2.0 (nixpkgs issue 606560).";
    files = [ "overlays/default.nix" ];
    undo = "Delete the devenv override and its comment.";
    check = "build";
    probe = pkgs.devenv;
  };

  moviepy-tests = {
    description = "moviepy's test suite skipped: its ffmpeg reader tests fail against nixpkgs' ffmpeg.";
    files = [ "overlays/default.nix" ];
    undo = "Delete the moviepy line (and its comment) from pythonPackagesExtensions.";
    check = "cache";
    probe = pkgs.python3Packages.moviepy;
  };

  hid-parser-flit = {
    description = "hid-parser's flit_core < 4 bound relaxed (nixpkgs PR 607160, merged 2026-12-26).";
    files = [ "overlays/default.nix" ];
    undo = "Delete the hid-parser override and its comment from pythonPackagesExtensions; if that leaves the extension empty, delete pythonPackagesExtensions too.";
    check = "cache";
    probe = pkgs.python3Packages.hid-parser;
  };

  python-doc = {
    description = "documentation.doc off in romeo's bwnelson container: python3.doc (the HTML manual) fails to build (nixpkgs issue 607229, fixed by PR 607275).";
    files = [ "nixos/romeo/containers/bwnelson.nix" ];
    undo = "Delete the documentation.doc.enable = false line and its comment.";
    check = "cache";
    probe = pkgs.python3.doc;
  };

  gam-pname = {
    description = "gam's pname set to gam7, its Python project name, for nixpkgs' pythonMetadataCheck.";
    files = [ "overlays/default.nix" ];
    undo = "In the gam override, delete the pname line and the comment paragraph about pythonMetadataCheck; keep the chardet relax.";
    check = "cache";
    probe = pkgs.gam;
  };
}
