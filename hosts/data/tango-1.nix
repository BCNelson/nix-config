# PLACEHOLDER. tango-1 is flashed from an image, so its real host key only exists
# after first boot. The private half of this key was discarded; it exists only so
# the host evaluates (nixos/secrets.nix reads it). Replace it with the box's
# /etc/ssh/ssh_host_ed25519_key.pub, then rekey, before declaring any secret for it.
{
  hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFr9hU5y3ari+7hliE4RKftbbxIIJmWjiMa4+JP56gvW tango-1 placeholder (pre-first-boot)";
}
