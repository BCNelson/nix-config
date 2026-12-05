# Plasma Bigscreen: KDE's 10-foot TV shell (revived for Plasma 6.7), for a box
# driven from the couch with a remote rather than a keyboard and mouse.
#
# nixpkgs packages it (kdePackages.plasma-bigscreen) but has no NixOS option, so
# this registers its Wayland session on top of Plasma 6 and logs straight into it.
{ pkgs, usernames, ... }:
let
  bigscreen = pkgs.kdePackages.plasma-bigscreen;
  tvUser = builtins.head usernames;
in
{
  services.desktopManager.plasma6.enable = true;
  xdg.portal.extraPortals = [ pkgs.kdePackages.xdg-desktop-portal-kde ];
  environment.systemPackages = [ bigscreen ];

  services.displayManager = {
    sessionPackages = [ bigscreen ];
    defaultSession = "plasma-bigscreen-wayland";
    # A TV box has no one to type a password at boot.
    autoLogin = {
      enable = true;
      user = tvUser;
    };
    sddm = {
      enable = true;
      wayland = {
        enable = true;
        compositor = "kwin";
      };
    };
  };

  # The home screen's header has a KDE Connect indicator that imports the
  # org.kde.kdeconnect QML module, which plasma-bigscreen doesn't depend on.
  # Without it the whole homescreen applet fails to load ("Type HomeScreen
  # unavailable") and the session comes up as an empty shell. This installs
  # kdeconnect and opens its ports (1714-1764), so a phone can drive the TV.
  programs.kdeconnect.enable = true;

  # plasma-bigscreen-inputhandler turns HDMI-CEC (the TV's own remote) and game
  # controllers into key presses through uinput.
  hardware.uinput.enable = true;
  users.users.${tvUser}.extraGroups = [ "input" "uinput" ];
}
