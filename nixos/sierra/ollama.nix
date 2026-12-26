{ inputs, ... }:
{
  services.ollama = {
    enable = true;
    host = "127.0.0.1";
    port = 11434;
    # Pinned: nixpkgs' ollama-vulkan 0.40.25 fails to build (see the
    # nixpkgs-last-good input in flake.nix). Back to pkgs.ollama-vulkan when fixed.
    package = inputs.nixpkgs-last-good.legacyPackages.x86_64-linux.ollama-vulkan; # workaround: ollama-vulkan
    environmentVariables = {
      # Enable Vulkan backend (RADV on the AMD Radeon GPU)
      OLLAMA_VULKAN = "1";
      # Maximize GPU layer usage
      OLLAMA_GPU_LAYERS = "-1";
    };
  };

  # Ensure ollama user has GPU access
  systemd.services.ollama.serviceConfig = {
    SupplementaryGroups = [ "render" "video" ];
  };
}
