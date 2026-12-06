# Steam Link: Valve's Remote Play client, streaming games from a PC running
# Steam (sierra) to the TV. Packaged from Valve's Raspberry Pi arm64 build;
# see pkgs/steamlink/package.nix and docs/steamlink.md.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.steamlink ];

  # Controller access (Steam Controller, DualSense, Xbox pads over hidraw) for
  # the logged-in seat user, instead of Valve's rules file, which wants a
  # plugdev group NixOS doesn't have. uinput and the input group come from the
  # Bigscreen role.
  hardware.steam-hardware.enable = true;
}
