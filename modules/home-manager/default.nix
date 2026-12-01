# Add your reusable home-manager modules to this directory, on their own file (https://nixos.wiki/wiki/Module).
# These should be stuff you would like to share with others, not your personal configurations.

{
  # List your module files here
  autostart = import ./autostart.nix;
  spool = import ./spool.nix;
  herdr-agent-parser = import ./herdr-agent-parser.nix;
  herdr-voice = import ./herdr-voice.nix;
}
