# The `agenix` CLI runs `nix run .#agenix-rekey.<system>.<app>`, so this
# stands in for `inputs.agenix-rekey.configure`, building the same apps from
# upstream's source with ../patches/agenix-rekey-rekey-on-write.patch applied.
#
# Upstream's `generate` and `edit` encrypt only to the master identities and
# then discard the plaintext, so every new or edited secret needed `agenix
# rekey`, which decrypts it again -- the step that wants the YubiKey/Solo
# touch. The patch writes the per-host copies (for local storage) while the
# plaintext is still at hand. `agenix rekey` is still what covers a new host
# or a changed host key.
#
# The patched tree is a derivation, so evaluating these apps is
# import-from-derivation. Only `agenix ...` evaluates them; host builds and CI
# use the unpatched module from the flake input. If upstream changes the
# patched files, applyPatches fails loudly: rebase the patch, or drop it if
# upstream grew the feature.
{
  inputs,
  userFlake,
  nixosConfigurations,
  systems ? [
    "x86_64-linux"
    "aarch64-linux"
  ],
}:
let
  inherit (inputs.nixpkgs-unstable) lib;
  allApps = [
    "edit-view"
    "generate"
    "rekey"
    "update-masterkeys"
  ];
in
lib.genAttrs systems (
  system:
  let
    pkgs = inputs.nixpkgs-unstable.legacyPackages.${system};
    src = pkgs.applyPatches {
      name = "agenix-rekey-patched";
      src = inputs.agenix-rekey;
      patches = [ ../patches/agenix-rekey-rekey-on-write.patch ];
    };
    nodes = import "${src}/nix/select-nodes.nix" {
      inherit nixosConfigurations lib;
      darwinConfigurations = { };
      homeConfigurations = { };
      collectHomeManagerConfigurations = true;
    };
  in
  lib.genAttrs allApps (
    app:
    import "${src}/apps/${app}.nix" {
      inherit
        nodes
        userFlake
        pkgs
        ;
      agePackage = p: p.rage;
      extraDecryptionArgs = [ ];
    }
  )
)
