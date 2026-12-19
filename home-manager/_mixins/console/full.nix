{ config, pkgs, ... }:

# Tier 3: full-sized hosts only.
#
# The workstation toolkit -- fish with plugins, atuin, direnv, bat and its
# extras, and the modern-unix replacements. Roughly 4.7 GiB per user, which is
# why thin clients get thin.nix instead. Dispatched from ./default.nix.
#
# tmux is deliberately not here. It used to be, but bcnelson moved to herdr, and
# this file is shared by every user -- so rather than have one user's choice
# decide the other's, the import now lives in each user's own config. See
# ../../hlnelson/default.nix.

{
  home = {
    # A Modern Unix experience
    # https://jvns.ca/blog/2022/04/12/a-list-of-new-ish--command-line-tools/
    packages = with pkgs; [
      fork-init # Initialize external devenv for forked repos
      asciinema # Terminal recorder
      bottom # Modern Unix `top`
      #   breezy # Terminal bzr client
      #   butler # Terminal Itch.io API client
      #   chafa # Terminal image viewer
      #   dconf2nix # Nix code from Dconf files
      #   debootstrap # Terminal Debian installer
      diffr # Modern Unix `diff`
      #   difftastic # Modern Unix `diff`
      #   dua # Modern Unix `du`
      #   duf # Modern Unix `df`
      dust # Modern Unix `du`
      entr # Modern Unix `watch`
      fd # Modern Unix `find`
      #   ffmpeg-headless # Terminal video encoder
      #   glow # Terminal Markdown renderer
      gping # Modern Unix `ping`
      #   hexyl # Modern Unix `hexedit`
      #   hyperfine # Terminal benchmarking
      #   jpegoptim # Terminal JPEG optimizer
      #   jiq # Modern Unix `jq`
      lazygit # Terminal Git client
      #   lurk # Modern Unix `strace`
      moor # Modern Unix `less` (formerly moar)
      #   neofetch # Terminal system info
      #   nixpkgs-review # Nix code review
      #   nurl # Nix URL fetcher
      #   nyancat # Terminal rainbow spewing feline
      #   optipng # Terminal PNG optimizer
      #   procs # Modern Unix `ps`
      #   quilt # Terminal patch manager
      ripgrep # Modern Unix `grep`
      tldr # Modern Unix `man`
      yazi # Modern Unix `ranger` -- also the "files" tab of the herdr workspace
      #        layout, see ../../bcnelson/_mixins/herdr/core.nix
      #   tokei # Modern Unix `wc` for code
      #   wget # Terminal downloader
      #   yq-go # Terminal `jq` for YAML
      nix-search-cli
      jq
    ];
  };

  programs = {
    atuin = {
      enable = true;
      enableBashIntegration = true;
      enableFishIntegration = true;
      flags = [
        "--disable-up-arrow"
      ];
      package = pkgs.unstable.atuin;
      settings = {
        auto_sync = true;
        dialect = "us";
        show_preview = true;
        style = "compact";
        sync_frequency = "1h";
        sync_address = "https://api.atuin.sh";
        update_check = false;
      };
    };
    bat = {
      enable = true;
      extraPackages = with pkgs.bat-extras; [
        batwatch
        # prettybat is a 3.2 GiB closure -- it is one shell script, but nixpkgs
        # wraps it with every formatter it supports (rustfmt, clang-tools,
        # prettier, shfmt), which drags in rustc, clang, llvm, gcc and nodejs.
        # That was ~68% of this profile, on every host, so that `bat` could
        # reformat a file before highlighting it. Run the formatter yourself.
      ];
    };
    # bottom = {
    #   enable = true;
    #   settings = {
    #     colors = {
    #       high_battery_color = "green";
    #       medium_battery_color = "yellow";
    #       low_battery_color = "red";
    #     };
    #     disk_filter = {
    #       is_list_ignored = true;
    #       list = [ "/dev/loop" ];
    #       regex = true;
    #       case_sensitive = false;
    #       whole_word = false;
    #     };
    #     flags = {
    #       dot_marker = false;
    #       enable_gpu_memory = true;
    #       group_processes = true;
    #       hide_table_gap = true;
    #       mem_as_value = true;
    #       tree = true;
    #     };
    #   };
    # };
    # dircolors = {
    #   enable = true;
    #   enableBashIntegration = true;
    #   enableFishIntegration = true;
    # };
    direnv = {
      enable = true;
      enableBashIntegration = true;
      nix-direnv = {
        enable = true;
      };
      # `use devenv_shared`: devenv shells on the system's nixpkgs pin, so
      # common tools are shared across projects. See the script for fallbacks.
      stdlib = builtins.replaceStrings [ "@jq@" ] [ "${pkgs.jq}/bin/jq" ] (builtins.readFile ./devenv-shared.sh);
    };
    # exa = {
    #   enable = true;
    #   enableAliases = true;
    #   icons = true;
    # };
    fish = {
      enable = true;
      shellAliases = {
        cat = "bat --paging=never --style=plain";
        diff = "diffr";
        # glow = "glow --pager";
        htop = "btm --basic --tree --dot_marker --process_memory_as_value";
        ip = "ip --color --brief";
        less = "bat --paging=always";
        more = "bat --paging=always";
        top = "btm --basic --tree --dot_marker --process_memory_as_value";
        # tree = "exa --tree";
      };
      interactiveShellInit = ''
        set fish_greeting # Disable greeting

        # Consistent syntax highlighting colors (classic fish dark palette)
        set -g fish_color_normal normal
        set -g fish_color_command 5c5cff
        set -g fish_color_keyword 5c5cff
        set -g fish_color_param 00cdcd
        set -g fish_color_option 00cdcd
        set -g fish_color_redirection 00cdcd --bold
        set -g fish_color_comment cd5c5c
        set -g fish_color_error ff0000
        set -g fish_color_escape 00ffff
        set -g fish_color_operator 00ffff
        set -g fish_color_end 00ff00
        set -g fish_color_quote cdcd00
        set -g fish_color_autosuggestion 9f9f9f
        set -g fish_color_user 00ff00
        set -g fish_color_host normal
        set -g fish_color_host_remote cdcd00
        set -g fish_color_cwd 00ff00
        set -g fish_color_cwd_root 00cd00
        set -g fish_color_status 00cd00
        set -g fish_color_cancel -r
        set -g fish_color_search_match --bold --background=7f7f7f
        set -g fish_color_selection --bold --background=7f7f7f
        set -g fish_color_valid_path --underline
        set -g fish_color_history_current --bold

        # Unset QT_PLUGIN_PATH to prevent Nix Qt plugins from breaking system Qt apps.
        # Nix Qt apps don't need this because wrapQtAppsHook sets it per-binary.
        # This must be here (not in sessionVariables) because nix.sh re-sets it after session vars.
        set -e QT_PLUGIN_PATH

        # direnv's fish hook only fires on fish_prompt, so a shell started as
        # `fish -ic 'some-agent'` (how the Herdr desktop app, and most launchers,
        # start claude/codex/...) runs the program before any prompt and never
        # loads the project's .envrc -- no devenv, no `use flake`. Export once
        # now. In an ordinary shell the first prompt's hook then finds nothing
        # changed, so this costs one quick direnv call per shell. The binary is
        # named directly so this does not depend on landing after the hook.
        ${config.programs.direnv.package}/bin/direnv export fish | source
      '';
      plugins = [
        {
          name = "done";
          inherit (pkgs.fishPlugins.done) src;
        }
        {
          name = "z";
          inherit (pkgs.fishPlugins.z) src;
        }
      ];
      functions = {
        fish_command_not_found = {
          body = ''
            nix-search --details -p $argv[1]
          '';
        };
        update = {
          body = ''
            argparse --name=update 'l/log' 'check' -- $argv
            if test $_flag_check
              systemctl status --no-pager auto-update.timer
              systemctl status --no-pager auto-update.service
            else
              systemctl start --no-block auto-update.service
            end
            if test $_flag_log
              journalctl -u auto-update.service -f
            end
          '';
        };
        fish_prompt = {
          body = ''
            set -l last_pipestatus $pipestatus
            set -lx __fish_last_status $status # Export for __fish_print_pipestatus.
            set -l normal (set_color normal)
            set -q fish_color_status
            or set -g fish_color_status red

            # Color the prompt differently when we're root
            set -l color_cwd $fish_color_cwd
            set -l suffix '>'
            if functions -q fish_is_root_user; and fish_is_root_user
                if set -q fish_color_cwd_root
                    set color_cwd $fish_color_cwd_root
                end
                set suffix '#'
            end

            # Write pipestatus
            # If the status was carried over (if no command is issued or if `set` leaves the status untouched), don't bold it.
            set -l bold_flag --bold
            set -q __fish_prompt_status_generation; or set -g __fish_prompt_status_generation $status_generation
            if test $__fish_prompt_status_generation = $status_generation
                set bold_flag
            end
            set __fish_prompt_status_generation $status_generation
            set -l status_color (set_color $fish_color_status)
            set -l statusb_color (set_color $bold_flag $fish_color_status)
            set -l prompt_status (__fish_print_pipestatus "[" "]" "|" "$status_color" "$statusb_color" $last_pipestatus)

            echo -n -s (prompt_login)' ' (set_color $color_cwd) (prompt_pwd) $normal (fish_vcs_prompt) $normal " "$prompt_status $suffix " "
          '';
        };
      };
    };
    # gh = {
    #   enable = true;
    #   extensions = with pkgs; [ gh-markdown-preview ];
    #   settings = {
    #     editor = "micro";
    #     git_protocol = "ssh";
    #     prompt = "enabled";
    #   };
    # };
    # git = {
    #   enable = true;
    #   delta = {
    #     enable = true;
    #     options = {
    #       features = "decorations";
    #       navigate = true;
    #       side-by-side = true;
    #     };
    #   };
    #   aliases = {
    #     lg = "log --color --graph --pretty=format:'%Cred%h%Creset -%C(yellow)%d%Creset %s %Cgreen(%cr) %C(bold blue)<%an>%Creset' --abbrev-commit";
    #   };
    #   extraConfig = {
    #     push = {
    #       default = "matching";
    #     };
    #     pull = {
    #       rebase = true;
    #     };
    #     init = {
    #       defaultBranch = "main";
    #     };
    #   };
    # #   ignores = [
    # #     "*.log"
    # #     "*.out"
    # #     ".DS_Store"
    # #     "bin/"
    # #     "dist/"
    # #     "result"
    # #   ];
    # };
    # gpg.enable = true;
    # home-manager.enable = true;
    # info.enable = true;
    # jq.enable = true;
    # micro = {
    #   enable = true;
    #   settings = {
    #     colorscheme = "simple";
    #     diffgutter = true;
    #     rmtrailingws = true;
    #     savecursor = true;
    #     saveundo = true;
    #     scrollbar = true;
    #   };
    # };
    # powerline-go = {
    #   enable = true;
    #   settings = {
    #     cwd-max-depth = 5;
    #     cwd-max-dir-size = 12;
    #     max-width = 60;
    #   };
    # };
    # zoxide = {
    #   enable = true;
    #   enableBashIntegration = true;
    #   enableFishIntegration = true;
    # };
  };
}
