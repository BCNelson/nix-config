# Moonlight: game streaming from Sunshine, on sierra (nixos/sierra/gamestream.nix)
# or romeo (nixos/romeo/gamestream.nix). It sits alongside Steam Link
# (./steamlink.nix), which pairs with Steam itself; see docs/steamlink.md for
# why sierra needs Sunshine for now.
#
# Pairing is one-time and by hand: pick the host in Moonlight on the TV, then
# type the PIN it shows into the host's Sunshine web UI.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.moonlight-qt ];
}
