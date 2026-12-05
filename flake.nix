{
  description = "Bcnleson's NixOS configuration";

  inputs = {
    # Flake utils
    flake-utils-plus.url = "github:gytis-ivaskevicius/flake-utils-plus";
    
    # Nixpkgs
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-unstable-small.url = "github:nixos/nixpkgs/nixos-unstable-small";

    # Pinned to the last nixos-unstable rev with patchelf 0.15, for the
    # trilium-server workaround in overlays/default.nix (nixpkgs#576412).
    # Pinned by rev so the daily bump can't move it. Remove with that overlay.
    nixpkgs-patchelf-0_15.url = "github:nixos/nixpkgs/f5c082a40f7571c266e74e80ae2e68aadd8a9fc7";

    # Home manager - always use unstable
    home-manager-unstable.url = "github:nix-community/home-manager/master";
    home-manager-unstable.inputs.nixpkgs.follows = "nixpkgs-unstable";

    agenix.url = "github:ryantm/agenix";
    agenix-rekey.url = "github:oddlama/agenix-rekey";
    agenix-rekey.inputs.nixpkgs.follows = "nixpkgs-unstable";
    agenix-template.url = "github:jhillyerd/agenix-template/1.0.0";

    authentik-nix = {
      url = "github:nix-community/authentik-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.home-manager.follows = "home-manager-unstable";
    };

    nix-formatter-pack.url = "github:Gerschtli/nix-formatter-pack";
    nix-formatter-pack.inputs.nixpkgs.follows = "nixpkgs-unstable";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs-unstable";

    nixos-hardware.url = "github:nixos/nixos-hardware";

    # Add the Nix User Repository (NUR)
    nur.url = "github:nix-community/NUR";

    nixos-generators = {
      url = "github:nix-community/nixos-generators";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote/v0.4.2";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    nix-darwin.url = "github:LnL7/nix-darwin/master";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs-unstable";

    nixarr.url = "github:rasmus-kirk/nixarr";

    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.home-manager.follows = "home-manager-unstable";
    };

    scaffold = {
      url = "github:BCNelson/ProjectTemplate";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    cadence = {
      url = "github:BCNelson/cadence";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Home First monorepo: tendant (+ Laya) NixOS modules and packages, run on
    # romeo (nixos/romeo/services/tendant.nix). Deliberately NOT following our
    # nixpkgs: its packages are built against its own pinned nixpkgs and pushed
    # to home-first.cachix.org, so overriding nixpkgs would mean compiling the
    # Flutter web bundle, Go server and Laya's torch stack locally.
    homefirst.url = "git+https://git.bcnelson.dev/home-first/homefirst";

    # The Android herdr-core client's repo. Only its overlay is used, for
    # herdr-agent-parser (modules/home-manager/herdr-agent-parser.nix); the
    # overlay builds with our nixpkgs. Its devenv input (for its dev shell)
    # still shows up in flake.lock, but is never fetched: nothing here reads it.
    herdr-android = {
      url = "git+https://git.bcnelson.dev/bcnelson/herdr-android";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Oscar OS (formerly graphene-nix): re-signed GrapheneOS OTAs, built and
    # served on romeo (nixos/romeo/services/graphene-ota.nix). Must stay a
    # public repo: CI and the hosts fetch inputs without credentials.
    #
    # Deliberately NOT `inputs.nixpkgs.follows`: on its own nixpkgs, oscar-os's
    # packages (the apps baked into the OTA image, oscar-rebuild) are the very
    # derivations its CI already built on romeo, so romeo's auto-update reuses
    # them. Following our nixpkgs changed gradle/jdk/stdenv and made every
    # oscar-os bump rebuild all the apps a second time (7-11 min, ~28G peak
    # on romeo, 2026-12). The price is a second nixpkgs in the lock and in
    # romeo's closure.
    oscar-os.url = "git+https://git.bcnelson.dev/bcnelson/oscar-os";

    # ABSync (AudioBookshelf -> USB players / Yoto) desktop app, installed on
    # sierra (home-manager/bcnelson/sierra.nix). Only its nix/package.nix is
    # used, built against the host's pkgs; its devenv/rust-overlay inputs (dev
    # shell only) are locked but never fetched. Must stay public.
    absync = {
      url = "git+https://git.bcnelson.dev/bcnelson/ABSync";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    system-manager = {
      url = "github:numtide/system-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Pi extensions are sourced and dependency-built by Nix rather than allowing
    # `pi install` to fetch mutable package contents at runtime.
    pi-mcp-adapter = {
      url = "github:nicobailon/pi-mcp-adapter/2606ec21d70ab0f6d862ecef5bc734c47d44034b";
      flake = false;
    };

    pi-permission-system = {
      url = "github:gotgenes/pi-packages/da9db2864cd40cc7902c2eae2ffccb8f7ac6a2bb";
      flake = false;
    };

    nixgl = {
      url = "github:nix-community/nixGL";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
  };

  outputs = inputs@{ self, flake-utils-plus, ... }:
    let
      libx = import ./lib { inherit inputs; stateVersion = "23.05"; outputs = self; };
    in
    flake-utils-plus.lib.mkFlake {
      inherit self inputs;

      supportedSystems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];

      channels.nixpkgs.input = inputs.nixpkgs;
      channels.nixpkgs-unstable.input = inputs.nixpkgs-unstable;
      # flake-utils-plus supplies nixpkgs.pkgs, so package policy belongs
      # in the channel import for the hosts that need it.
      channels.romeo = {
        input = inputs.nixpkgs-unstable;
        config.permittedInsecurePackages = [
          "dotnet-sdk-6.0.428"
          "aspnetcore-runtime-6.0.36"
        ];
      };
      channels.sierra = {
        input = inputs.nixpkgs-unstable;
        # Ventoy ships vendor binary blobs. Match by name so updates do not
        # require changing the exception (nixpkgs#404663).
        config.allowInsecurePredicate = pkg: inputs.nixpkgs-unstable.lib.getName pkg == "ventoy";
      };
      channels.xray = {
        input = inputs.nixpkgs-unstable;
        config.permittedInsecurePackages = [ "libsoup-2.74.3" ];
      };
      channels.nixpkgs-unstable-small.input = inputs.nixpkgs-unstable-small;
      channels.nixpkgs-unstable-small-patched = {
        input = inputs.nixpkgs-unstable-small;
        patches = [ ./patches/405787.patch ];
      };

      channelsConfig.allowUnfree = true;

      hostDefaults = {
        system = "x86_64-linux";
        modules = [
          inputs.agenix.nixosModules.default
          inputs.agenix-rekey.nixosModules.default
          inputs.agenix-template.nixosModules.default
          inputs.authentik-nix.nixosModules.default
        ] ++ (builtins.attrValues (import ./modules/nixos));
      };

      hosts = {
        "tango-1" = libx.mkHost { hostname = "tango-1"; usernames = [ "bcnelson" ]; desktop = "bigscreen"; system = "aarch64-linux"; };
        # INSERT_NEW_HOST_CONFIG_HERE
        "wyse-1" = libx.mkHost { hostname = "wyse-1"; usernames = [ "bcnelson" ]; };
        "qilin-1" = libx.mkHost { hostname = "qilin-1"; usernames = [ "bcnelson" "ldporter" ]; desktop = "kde6"; };
        "xray-3" = libx.mkHost { hostname = "xray-3"; usernames = [ "bcnelson" "hlnelson" ]; desktop = "kde6"; channelName = "xray"; };
        "charlie-1" = libx.mkHost { hostname = "charlie-1"; usernames = [ "bcnelson" ]; };
        "golf-4" = libx.mkHost { hostname = "golf-4"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "golf-3" = libx.mkHost { hostname = "golf-3"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "bravo-1" = libx.mkHost { hostname = "bravo-1"; usernames = [ "bcnelson" "brnelson" "hlnelson" ]; desktop = "kde6"; };
        "ryuu-2" = libx.mkHost { hostname = "ryuu-2"; usernames = [ "bcnelson" ]; };
        "berg-1" = libx.mkHost { hostname = "berg-1"; usernames = [ "bcnelson" "dsross" ]; desktop = "kde6"; };
        "sierra-2" = libx.mkHost { hostname = "sierra-2"; usernames = [ "bcnelson" ]; desktop = "kde6"; channelName = "sierra"; };
        "xray-2" = libx.mkHost { hostname = "xray-2"; usernames = [ "bcnelson" "hlnelson" ]; desktop = "kde6"; channelName = "xray"; };
        "golf-2" = libx.mkHost { hostname = "golf-2"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "iso_console" = libx.mkHost {
          hostname = "iso_console";
          usernames = [ "nixos" ];
          # Take the installer module from the same nixpkgs as the channel:
          # mixing them breaks whenever unstable-small drops an option
          # unstable still sets (e.g. boot.initrd.systemd.enable).
          nixosMods = inputs.nixpkgs-unstable-small + "/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix";
          channelName = "nixpkgs-unstable-small-patched";
        };
        "iso_desktop" = libx.mkHost { 
          hostname = "iso_desktop";
          usernames = [ "nixos" ];
          nixosMods = inputs.nixpkgs-unstable + "/nixos/modules/installer/cd-dvd/installation-cd-graphical-calamares.nix";
          desktop = "kde6";
        };
        "romeo-2" = libx.mkHost { hostname = "romeo-2"; usernames = [ "bcnelson" ]; channelName = "romeo"; };
        "whiskey-1" = libx.mkHost { hostname = "whiskey-1"; usernames = [ "bcnelson" ]; nixosMods = inputs.disko.nixosModules.disko; };
        "vor-2" = libx.mkHost { hostname = "vor-2"; usernames = [ "bcnelson" ]; };
      };

      outputsBuilder = channels: let
        pkgs = channels.nixpkgs-unstable;
      in {
        formatter = inputs.nix-formatter-pack.lib.mkFormatter {
          inherit pkgs;
          config.tools = {
            alejandra.enable = false;
            deadnix.enable = true;
            statix.enable = true;
          };
        };

        packages = import ./pkgs pkgs;

        devShells = let
          pkgsWithOverlays = import inputs.nixpkgs-unstable {
            inherit (pkgs.stdenv.hostPlatform) system;
            config.allowUnfree = true;
            overlays = [
              inputs.agenix-rekey.overlays.default
              inputs.rust-overlay.overlays.default
              self.overlays.modifications
            ];
          };
        in import ./shell.nix {
          inherit inputs;
          outputs = self;
          pkgs = pkgsWithOverlays;
          inherit (pkgs.stdenv.hostPlatform) system;
          inherit (inputs.nixpkgs-unstable) lib;
        };
      };

      overlays = import ./overlays { inherit inputs; };
      nixosModules = import ./modules/nixos;
      homeModules = import ./modules/home-manager;

      # Standalone home-manager for non-NixOS hosts
      homeConfigurations = {
        "bcnelson@redo-3" = libx.mkStandaloneHome {
          hostname = "redo-3";
          username = "bcnelson";
          desktop = "kde6";
        };
      };

      # system-manager for non-NixOS hosts
      systemConfigs = {
        "redo-3" = libx.mkSystemManager {
          hostname = "redo-3";
          usernames = [ "bcnelson" ];
          desktop = "kde6";
        };
      };

      # oscar-os phones (Declarative Android): `oscar-rebuild switch --flake .#<name>`
      # builds androidConfigurations.<name>.config.build.bundle and applies it
      # over USB. See phones/caiman.nix.
      androidConfigurations = {
        caiman = inputs.oscar-os.lib.androidSystem { modules = [ ./phones/caiman.nix ]; };
      };

      # system-manager hosts carry age.secrets too (see
      # ./system-manager/_mixins/agenix.nix), and agenix-rekey only ever reads
      # `config.age.rekey` and `config.age.secrets` off a node -- nothing
      # NixOS-specific -- so passing their configs alongside the NixOS ones makes
      # `just rekey` cover every host uniformly. `makeSystemConfig` returns the
      # toplevel derivation with config in passthru; project just that attribute
      # rather than handing agenix-rekey a derivation to walk.
      agenix-rekey = inputs.agenix-rekey.configure {
        nixosConfigurations =
          self.nixosConfigurations
          // builtins.mapAttrs (_: cfg: { inherit (cfg) config; }) self.systemConfigs;
        userFlake = self;
      };
    };
}
