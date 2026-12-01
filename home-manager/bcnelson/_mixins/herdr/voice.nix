{outputs, ...}: {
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
    # Speech to text stays here, on this GPU (the module's default Vulkan
    # build): with the model on romeo, small.en's ~0.5 GB is easily spared.
  };
}
