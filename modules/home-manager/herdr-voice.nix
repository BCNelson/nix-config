# herdr-voice: voice calls with the coding agents beside herdr-core (`hc`).
#
# Built from git.bcnelson.dev/bcnelson/herdr-android (the flake input of that
# name; its overlay lands in overlays/default.nix `additions`). The Android app
# places a call over `ssh ... herdr-voice connect`; the daemon hears it
# (whisper.cpp), works out what was meant with a model on an OpenAI-compatible
# endpoint (Ollama), drives the agents through herdr-agent-parser, and speaks
# the answer (Piper). See herdr-voice/README.md in that repo.
#
# User services, like herdr-agent-parser's (./herdr-agent-parser.nix), and for
# the same reasons: core is per user, the daemon finds core's and the parser's
# sockets under $XDG_RUNTIME_DIR, and retries both on its own, so no ordering
# against them is needed. One daemon per core session.
#
# Speech to text is a whisper-server of its own, kept loaded so a turn is
# heard in ~0.1 s on the GPU (voxtype loads its model per dictation instead:
# fine for dictation, too slow for a conversation). Text to speech is Piper on
# the CPU, run per sentence; it needs no server.
#
# The daemon reads its config only at start. The config file is a store path in
# the unit's environment, so any change to it changes the unit and
# home-manager restarts the daemon on switch; a call in progress drops and the
# phone reconnects on its own.
#
# Import with `outputs.homeModules.herdr-voice` (see ./default.nix).
{
  config,
  lib,
  pkgs,
  osConfig ? null,
  ...
}: let
  cfg = config.services.herdr-voice;
  toml = pkgs.formats.toml {};

  # Piper finds a voice's settings beside it, as <voice>.onnx.json.
  piperVoice = pkgs.linkFarm "piper-voice" [
    {
      name = "voice.onnx";
      path = cfg.tts.voice;
    }
    {
      name = "voice.onnx.json";
      path = cfg.tts.voiceConfig;
    }
  ];

  # The local Ollama, when this machine runs one (home-manager as a NixOS module).
  localOllama =
    if osConfig != null && (osConfig.services.ollama.enable or false)
    then "http://${osConfig.services.ollama.host}:${toString osConfig.services.ollama.port}/v1"
    else null;

  settings = lib.recursiveUpdate {
    llm = {
      inherit (cfg.llm) url model;
      # Thinking off: a voice turn can't wait for it.
      extra.reasoning_effort = "none";
    };
    stt = {
      kind = "whisper_cpp";
      url = "http://127.0.0.1:${toString cfg.whisper.port}";
      language = "en";
    };
    tts = {
      kind = "piper";
      command = lib.getExe' cfg.tts.package "piper";
      model = "${piperVoice}/voice.onnx";
    };
  } cfg.settings;

  configFile = toml.generate "herdr-voice.toml" settings;

  unitName = session:
    if session == "default"
    then "herdr-voice"
    else "herdr-voice-${session}";
in {
  options.services.herdr-voice = {
    enable = lib.mkEnableOption "herdr-voice, voice calls with herdr-core's agents";

    package = lib.mkPackageOption pkgs "herdr-voice" {};

    sessions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["default"];
      description = "herdr-core sessions (HC_SESSION) to run a daemon for, one each.";
    };

    llm = {
      url = lib.mkOption {
        type = lib.types.str;
        default = localOllama;
        defaultText = lib.literalExpression ''"http://<services.ollama.host>:<port>/v1" when this machine runs Ollama'';
        description = "OpenAI-compatible endpoint (base URL; /chat/completions is added) of a model with tool calls.";
      };
      model = lib.mkOption {
        type = lib.types.str;
        default = "gemma4:12b";
        description = "Model name at that endpoint.";
      };
    };

    whisper = {
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.whisper-cpp-vulkan;
        defaultText = lib.literalExpression "pkgs.whisper-cpp-vulkan";
        description = "whisper.cpp with its server. The Vulkan build runs on AMD and Intel GPUs; pkgs.whisper-cpp for the CPU.";
      };
      model = lib.mkOption {
        type = lib.types.path;
        default = pkgs.fetchurl {
          url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.en.bin";
          hash = "sha256-xhONbVjsyDIgl+D5h8MvG+i7ChhTKj+I9zTRu/nEHl0=";
        };
        defaultText = lib.literalMD "ggml-small.en (466 MB): hears names well, ~0.1 s a turn on a GPU, ~1 s on a CPU";
        description = "A ggml whisper model.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8178;
        description = "Loopback port for whisper-server.";
      };
      threads = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "CPU threads for whisper-server.";
      };
    };

    tts = {
      package = lib.mkPackageOption pkgs "piper-tts" {};
      voice = lib.mkOption {
        type = lib.types.path;
        default = pkgs.fetchurl {
          url = "https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/lessac/medium/en_US-lessac-medium.onnx";
          hash = "sha256-Xv4J5pkCGHgnr2RuGm6dJp3udp+Yd9F7FrG0buqvAZ8=";
        };
        defaultText = lib.literalMD "en_US-lessac-medium";
        description = "A Piper voice (.onnx).";
      };
      voiceConfig = lib.mkOption {
        type = lib.types.path;
        default = pkgs.fetchurl {
          url = "https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/lessac/medium/en_US-lessac-medium.onnx.json";
          hash = "sha256-7+GcQXvtBV8taZCCSMa6ZQ+hNbyGiw5quz2hgdq2kKA=";
        };
        defaultText = lib.literalMD "en_US-lessac-medium's .onnx.json";
        description = "That voice's .onnx.json.";
      };
    };

    settings = lib.mkOption {
      inherit (toml) type;
      default = {};
      example = {
        voice.verbosity = "detailed";
        vad.end_ms = 900;
      };
      description = "More of herdr-voice's config.toml (see its README), merged over what the options above set.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.llm.url != null;
        message = "services.herdr-voice.llm.url: this machine runs no Ollama; set the endpoint of one that does.";
      }
    ];

    # For the CLI (status, doctor, chat, focus, agent-instructions). The phone
    # runs `connect` by the absolute path the daemon publishes, not through PATH.
    home.packages = [cfg.package];

    xdg.configFile."herdr-voice/config.toml".source = configFile;

    systemd.user.services =
      {
        herdr-voice-whisper = {
          Unit.Description = "whisper.cpp speech to text for herdr-voice";
          Service = {
            ExecStart = lib.escapeShellArgs [
              (lib.getExe' cfg.whisper.package "whisper-server")
              "--model"
              cfg.whisper.model
              "--host"
              "127.0.0.1"
              "--port"
              (toString cfg.whisper.port)
              "--threads"
              (toString cfg.whisper.threads)
            ];
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = ["default.target"];
        };
      }
      // lib.listToAttrs (map (session:
        lib.nameValuePair (unitName session) {
          Unit = {
            Description = "herdr-voice for herdr-core session ${session}";
            # Not Requires: without whisper a call still connects and says
            # what's wrong, and the next turn works once it's back.
            Wants = ["herdr-voice-whisper.service"];
            After = ["herdr-voice-whisper.service"];
          };
          Service = {
            ExecStart = "${lib.getExe cfg.package} serve";
            Environment = [
              "HC_SESSION=${session}"
              "HVOICE_CONFIG=${configFile}"
            ];
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = ["default.target"];
        })
      cfg.sessions);
  };
}
