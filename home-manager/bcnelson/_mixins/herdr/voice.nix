{inputs, outputs, ...}: {
  # Voice calls with this machine's agents from the Android app. See the module
  # for what runs and why.
  imports = [outputs.homeModules.herdr-voice];

  services.herdr-voice = {
    enable = true;
    # The model runs on romeo's B580 (nixos/romeo/services/ollama.nix), where
    # gemma4:12b fits whole and stays loaded for an hour: a voice turn is
    # ~0.4 s there. Here it doesn't fit beside the desktop in the RX 6650 XT's
    # 8 GB and mostly runs on the CPU, at 5-10 s a turn. The daemon loads it
    # with a one-token request as each call starts, so a cold romeo costs the
    # greeting, not the first question. Reached through romeo's LAN/tailnet
    # vhost, the same way Home Assistant does.
    llm = {
      url = "https://ollama.h.b.nel.family/v1";
      model = "gemma4:12b";
    };
    # Speech to text stays here, on this GPU (the Vulkan build): with the
    # model on romeo, small.en's ~0.5 GB is easily spared. Pinned to
    # nixpkgs-last-good (flake.nix) while today's whisper-cpp-vulkan fails to
    # build; drop the line once it does.
    whisper.package = inputs.nixpkgs-last-good.legacyPackages.x86_64-linux.whisper-cpp-vulkan; # workaround: whisper-cpp-vulkan
    #
    # Speech: Kokoro's af_sarah, picked by ear from Kokoro's and Piper's voices,
    # at 1.35x. Kokoro stays loaded on the CPU here: ~0.4 s for a short
    # sentence, ~0.8 s for a long one.
    tts = {
      engine = "kokoro";
      kokoro.voice = "af_sarah";
      speed = 1.35;
    };
  };
}
