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
# fine for dictation, too slow for a conversation). Text to speech is either
# Piper on the CPU, run per sentence with no server, or (tts.engine = "kokoro")
# Kokoro-82M kept loaded in a server of its own, herdr-voice-kokoro.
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

  # Kokoro's voices as <name>.pt in one folder, the way its server reads them.
  kokoroVoices = pkgs.linkFarm "kokoro-voices" (lib.mapAttrsToList (name: path: {
      name = "${name}.pt";
      inherit path;
    })
    cfg.tts.kokoro.voices);

  kokoro = cfg.tts.engine == "kokoro";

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
    tts =
      {
        # The daemon's speed is a length scale: below 1 is faster.
        speed = 1.0 / cfg.tts.speed;
      }
      // (
        if kokoro
        then {
          kind = "openai";
          url = "http://127.0.0.1:${toString cfg.tts.kokoro.port}";
          voice = cfg.tts.kokoro.voice;
          openai_model = "kokoro";
        }
        else {
          kind = "piper";
          command = lib.getExe' cfg.tts.package "piper";
          model = "${piperVoice}/voice.onnx";
        }
      );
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
      engine = lib.mkOption {
        type = lib.types.enum ["piper" "kokoro"];
        default = "piper";
        description = ''
          Text to speech: "piper" runs Piper once per sentence (no server, ~1 s a
          sentence); "kokoro" keeps Kokoro-82M loaded in a server of its own
          (herdr-voice-kokoro): more natural, ~0.4-0.8 s a sentence on a CPU.
        '';
      };

      speed = lib.mkOption {
        type = lib.types.numbers.between 0.5 3.0;
        default = 1.0;
        example = 1.35;
        description = "How fast it talks, as a multiple of the voice's normal pace.";
      };

      kokoro = let
        # Pinned to one revision of the model repository, so nothing changes under us.
        hf = file: hash:
          pkgs.fetchurl {
            url = "https://huggingface.co/hexgrad/Kokoro-82M/resolve/f3ff3571791e39611d31c381e3a41a3af07b4987/${file}";
            inherit hash;
          };
      in {
        package = lib.mkPackageOption pkgs "herdr-voice-kokoro" {};
        voice = lib.mkOption {
          type = lib.types.str;
          default = "af_sarah";
          description = "Which of `voices` to speak with. The first letter is the accent: a = American, b = British.";
        };
        voices = lib.mkOption {
          type = lib.types.attrsOf lib.types.path;
          default.af_sarah = hf "voices/af_sarah.pt" "sha256-Sb02TqO+nrPpaF6PmhVEjEiDESp8D/erE5+kCIsIzvk=";
          defaultText = lib.literalMD "af_sarah";
          example = lib.literalExpression ''
            {
              af_heart = pkgs.fetchurl {
                url = "https://huggingface.co/hexgrad/Kokoro-82M/resolve/<rev>/voices/af_heart.pt";
                hash = "...";
              };
            }
          '';
          description = "Kokoro voices (`voices/<name>.pt` in hexgrad/Kokoro-82M) by name.";
        };
        model = lib.mkOption {
          type = lib.types.path;
          default = hf "kokoro-v1_0.pth" "sha256-SW26EY0aWPXz2y78iNvcIW4Eg/yJ/m5H7h8sU/GK0eQ=";
          defaultText = lib.literalMD "Kokoro-82M v1.0's weights (327 MB)";
          description = "The model's weights.";
        };
        config = lib.mkOption {
          type = lib.types.path;
          default = hf "config.json" "sha256-WrsB4kA7ByvwPQT94WBEPiCdeg2tSaQjvhUZa5tDwX8=";
          defaultText = lib.literalMD "Kokoro-82M v1.0's config.json";
          description = "The model's config.json.";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 8179;
          description = "Loopback port for the Kokoro server.";
        };
        threads = lib.mkOption {
          type = lib.types.ints.positive;
          default = 8;
          description = "CPU threads for Kokoro.";
        };
      };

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
      {
        assertion = !kokoro || cfg.tts.kokoro.voices ? ${cfg.tts.kokoro.voice};
        message = "services.herdr-voice.tts.kokoro.voice: ${cfg.tts.kokoro.voice} isn't in tts.kokoro.voices; add its .pt there.";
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
      // lib.optionalAttrs kokoro {
        herdr-voice-kokoro = {
          Unit.Description = "Kokoro text to speech for herdr-voice";
          Service = {
            ExecStart = lib.escapeShellArgs [
              (lib.getExe cfg.tts.kokoro.package)
              "--config"
              cfg.tts.kokoro.config
              "--model"
              cfg.tts.kokoro.model
              "--voices"
              kokoroVoices
              "--host"
              "127.0.0.1"
              "--port"
              (toString cfg.tts.kokoro.port)
              "--threads"
              (toString cfg.tts.kokoro.threads)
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
            Wants = ["herdr-voice-whisper.service"] ++ lib.optional kokoro "herdr-voice-kokoro.service";
            After = ["herdr-voice-whisper.service"] ++ lib.optional kokoro "herdr-voice-kokoro.service";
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
