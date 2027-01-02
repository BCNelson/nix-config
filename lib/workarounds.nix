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

  absync = {
    description = "absync built from nixpkgs-last-good: an old crate in its Cargo.lock fails const-eval (E0080) on the newer rustc.";
    files = [ "home-manager/bcnelson/sierra.nix" ];
    undo = "Build it with pkgs.callPackage again instead of inputs.nixpkgs-last-good.legacyPackages.x86_64-linux.callPackage, and drop the pin comment.";
    check = "build";
    probe = pkgs.callPackage "${inputs.absync}/nix/package.nix" { };
  };

  gam-pname = {
    description = "gam's pname set to gam7, its Python project name, for nixpkgs' pythonMetadataCheck.";
    files = [ "overlays/default.nix" ];
    undo = "In the gam override, delete the pname line and the comment paragraph about pythonMetadataCheck; keep the chardet relax.";
    check = "cache";
    probe = pkgs.gam;
  };
}
