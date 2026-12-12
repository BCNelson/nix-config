# Shell for bootstrapping flake-enabled nix and home-manager
# You can enter it through 'nix develop' or (legacy) 'nix-shell'

{ pkgs ? (import ./nixpkgs.nix) { }, system, lib, outputs, inputs ? { }, ... }:
let
  # `minimal` (rustc, cargo, rust-std) rather than `default`: the default
  # profile also pulls in rust-docs, tens of thousands of HTML files that
  # rust-overlay unpacks and symlink-joins locally (nothing caches them) on
  # every rust-overlay bump, which made entering the shell slow. rust-analyzer
  # comes from nixpkgs below.
  rustpkg = pkgs.rust-bin.stable.latest.minimal.override {
    extensions = [ "rust-src" "clippy" "rustfmt" ];
  };
  rustPackages = with pkgs; [
    rustpkg
    openssl
    pkg-config
    cargo-deny
    cargo-edit
    cargo-watch
    rust-analyzer
    cmake
  ];
in
{
  default = pkgs.mkShell {
    # Enable experimental features without having to specify the argument
    NIX_CONFIG = "experimental-features = nix-command flakes";
    JUST_UNSTABLE = "true"; #Must be enabled for just modules to work
    env = {
      # Required by rust-analyzer
      RUST_SRC_PATH = "${rustpkg}/lib/rustlib/src/rust/library";
    };
    nativeBuildInputs = with pkgs; [
      go
      gopls
      nix
      home-manager
      git
      git-crypt
      gnupg
      pinentry-tty
      just
      qemu
      zstd
      opentofu
      nixd
      alejandra
      agenix-rekey
      age-plugin-yubikey
      age-plugin-fido2-hmac
      repomix

      bitwarden-cli
      nil

      # Local SSH MCP server, consumed by .mcp.json as a bare `ssh-mcp` command
      outputs.packages.${system}.ssh-mcp
      # Agent tooling (`nixcfg`, and `nixcfg-mcp serve` for .mcp.json); see AGENTS.md
      outputs.packages.${system}.nixcfg-mcp
    ] ++ lib.optionals (lib.hasInfix "linux" system) ([
      pkgs.quickemu
      pkgs.qemu
      (pkgs.writeShellScriptBin "qemu-system-x86_64-uefi" ''
        ${pkgs.qemu}/bin/qemu-system-x86_64 \
          -bios ${pkgs.OVMF.fd}/FV/OVMF.fd \
          "$@"
      '')
    ]
    # Applies phones/*.nix (androidConfigurations): `oscar-rebuild switch
    # --flake .#caiman`. From the same oscar-os input that builds the bundle,
    # so the CLI and the bundle format move together on every lock bump. USB
    # access comes from the package's udev rules (nixos/sierra/default.nix).
    ++ lib.optional (inputs ? oscar-os) inputs.oscar-os.packages.${system}.oscar-rebuild)
    ++ rustPackages;
  };
}
