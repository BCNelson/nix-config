{ lib, ... }:
# Sunshine game streaming from sierra's own Plasma desktop, for Moonlight on
# tango (nixos/tango/moonlight.nix) and anything else on the LAN or tailnet.
#
# Why Sunshine as well as Steam Link: Steam's capture on a KDE Wayland session
# doesn't work here (docs/steamlink.md). Without -pipewire it reads the game's
# X11 window, which only ever holds the first frame (Forza's splash logo);
# with -pipewire it asks the screen-cast portal, which pops a dialog on every
# stream and can't be pre-approved from Nix. Sunshine captures the screen
# straight from the GPU (KMS), so there is no portal and nothing to approve.
#
# Unlike romeo's headless sessions (nixos/romeo/gamestream.nix), this streams
# the logged-in desktop as it is: whatever is on the screen is what the TV sees.
#
# One-time, by hand: open https://localhost:47990 on sierra to create the web
# UI login (Sunshine asks on the first visit), then pair each Moonlight client
# by typing its PIN there. Both are kept in ~/.config/sunshine.
{
  services.sunshine = {
    enable = true;
    # Started with the graphical session (a user service), so it streams the
    # desktop that is actually logged in.
    autoStart = true;
    # KMS capture needs cap_sys_admin; see the wrapper override below.
    capSysAdmin = true;
    openFirewall = true;
    settings = {
      # Grab the screen from the GPU rather than through the portal, which
      # would ask for permission on every stream.
      capture = "kms";
      # The RX 6650 XT encodes through VA-API (radeonsi).
      encoder = "vaapi";
    };
  };

  # The module's capSysAdmin only grants cap_sys_admin. Sunshine also wants
  # cap_sys_nice for its capture/encode thread priority and a high-priority EGL
  # context (same override as romeo).
  security.wrappers.sunshine.capabilities = lib.mkForce "cap_sys_admin,cap_sys_nice+p";
}
