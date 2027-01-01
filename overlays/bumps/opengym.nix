# nixpkgs merged openGym on 2026-12-31 (PR #566279) and nixos-unstable does not
# have it yet; 1.2.9, which we ran until then, has known security holes. Copied
# unchanged from nixpkgs master. Delete this file and pkgs/opengym/{package,
# frontend,media}.nix + update.sh once the channel ships it: from then on the
# daily flake bump is what keeps openGym current.
{ final, ... }: final.callPackage ../../pkgs/opengym/package.nix { }
