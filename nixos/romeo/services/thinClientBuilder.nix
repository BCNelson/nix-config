{ config, lib, ... }:

let
  thinClients = import ../../../hosts/thin-clients.nix;

  # Hosts that pull prebuilt closures through the same manifest/cache path as the
  # thin clients, without being thin clients (no thin-client role). tango-1 is an
  # aarch64 TV box whose kernel is cross-compiled from x86_64, so it can't build
  # its own system; it enables services.bcnelson.thinClient itself.
  prebuiltHosts = [ "tango-1" ];

  # Name baked into every signature, so it must match the public key clients
  # trust. Changing it means re-signing every published closure.
  keyName = "nixcache.nel.family-1";
in
{
  # tango's Chromium is built here; see the module.
  imports = [ ../../_mixins/chromium-ccache-builder.nix ];

  config = lib.mkMerge [
    {
      # The key the builder signs published closures with. agenix generates it
      # (`just generate-secrets`), encrypted to the master identities --
      # encryption needs only their public halves, so that step wants no
      # hardware key; `just rekey` still does.
      #
      # The generator also drops the public half next to the .age file. Clients
      # have to trust that key at *evaluation* time, so it has to be committed
      # in the clear -- this is the same adjacent-file trick agenix-rekey's own
      # wireguard example uses.
      age.secrets.nix_cache_key = {
        rekeyFile = ../../../secrets/store/romeo/nix_cache_key.age;
        generator = {
          tags = [ "nix-cache" ];
          script = { pkgs, lib, file, ... }: ''
            priv=$(${pkgs.nix}/bin/nix key generate-secret \
              --extra-experimental-features nix-command --key-name ${keyName})
            ${pkgs.nix}/bin/nix key convert-secret-to-public \
              --extra-experimental-features nix-command <<< "$priv" \
              > ${lib.escapeShellArg (lib.removeSuffix ".age" file + ".pub")}
            echo "$priv"
          '';
        };
      };
    }

    {
      # tango-1's closure is aarch64-linux. Its kernel, Wi-Fi module and U-Boot
      # cross-compile natively here; the rest is substituted from cache.nixos.org
      # except a few hundred small derivations (config files, units, locales),
      # which build under qemu-user. NixOS adds aarch64-linux to nix's
      # extra-platforms for us.
      boot.binfmt.emulatedSystems = [ "aarch64-linux" ];
    }

    (lib.mkIf (thinClients ++ prebuiltHosts != [ ]) {
      services.bcnelson.thinClientBuilder = {
        enable = true;
        hosts = thinClients ++ prebuiltHosts;
        # The same checkout auto-update rebuilds this machine from, so a closure
        # a thin client can see always comes from a commit romeo itself has
        # already built successfully.
        configPath = config.services.bcnelson.autoUpdate.path;
        signingKeyFile = config.age.secrets.nix_cache_key.path;
        # Document root of the binary cache vhost, so anything copied here is
        # immediately fetchable at https://<domain>/.
        cacheDir = "/var/public-nix-cache";
        inherit (config.services.bcnelson.binary-cache-proxy) domain;
      };
    })
  ];
}
