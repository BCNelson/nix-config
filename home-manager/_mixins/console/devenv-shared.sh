# shellcheck shell=bash
# The single-quoted jq programs use jq's own $variables.
# shellcheck disable=SC2016
# direnv stdlib: `use devenv_shared [--keep INPUT]... [extra use-flake args]`
#
# Loads a devenv flake shell like `use flake . --impure`, but points the
# project's nixpkgs (and devenv's rust-overlay) at the pins this machine's
# NixOS config publishes in /etc/nix/registry.json. Every project then builds
# against the same stable nixpkgs revision, so a common tool (go, node, git,
# gopls, ...) is one store path, fetched once, instead of one copy per
# project lock. The pins move when nix-config's flake.lock moves; no project
# needs a commit for that.
#
# It never touches the project's flake.lock, and it degrades to it:
#   - an input listed with --keep keeps its locked revision ("--keep devenv"
#     keeps everything under devenv/);
#   - an input the project's lock doesn't have, or one that merely follows
#     another input, is left alone;
#   - a registry id the system doesn't publish as a pinned path is skipped.
# A project that needs one tool at an exact version gives it its own input
# under another name (e.g. nixpkgs-go); only the inputs named below are ever
# overridden. People without this helper use the .envrc fallback, plain
# `use flake`, and get exactly what the lock pins.

use_devenv_shared() {
  local -a keep=() extra=() overrides=()
  while (($#)); do
    case $1 in
      --keep)
        keep+=("${2:?--keep needs an input name}")
        shift 2
        ;;
      *)
        extra+=("$1")
        shift
        ;;
    esac
  done

  # Input path in the project's flake -> registry id to point it at.
  # nixpkgs-stable is a stable release (nix-config's flake.nix), not the
  # system's own unstable nixpkgs: dev shells share with each other, not with
  # the system.
  local -A wants=(
    [nixpkgs]=nixpkgs-stable
    [devenv/nixpkgs]=nixpkgs-stable
    [devenv/rust-overlay]=rust-overlay
  )
  # Overridable only to test a registry before the system is rebuilt with it.
  local registry=${DEVENV_SHARED_REGISTRY:-/etc/nix/registry.json} lock=./flake.lock

  if [[ -r $registry && -r $lock ]]; then
    local input target k kept
    while IFS= read -r input; do
      kept=0
      for k in "${keep[@]}"; do
        if [[ $input == "$k" || $input == "$k"/* ]]; then kept=1; fi
      done
      ((kept)) && continue

      # Present in the lock as a real input (a node), not a follows.
      @jq@ -e --arg p "$input" '
        . as $doc
        | reduce ($p | split("/"))[] as $s ("root";
            if . == null then null
            else ($doc.nodes[.].inputs // {})[$s] | if type == "string" then . else null end
            end)
        | . != null' "$lock" >/dev/null || continue

      target=$(@jq@ -r --arg id "${wants[$input]}" '
        first(.flakes[]
          | select(.from.type == "indirect" and .from.id == $id and .to.type == "path")
          | "path:" + .to.path) // empty' "$registry")
      [[ -n $target ]] || continue

      overrides+=(--override-input "$input" "$target")
    done < <(printf '%s\n' "${!wants[@]}" | sort)
  fi

  # nix-direnv keys its cache on the flake ref alone and checks freshness with
  # `-nt`, which follows /etc/nix/registry.json into the store (mtime 1970), so
  # neither a system update nor a --keep change would ever reload the shell.
  # Record what we resolved and rewrite the stamp only when it changes; the
  # watch then fires exactly when the pins do.
  local layout stamp pins
  layout=$(direnv_layout_dir)
  stamp="$layout/devenv-shared.pins"
  pins=$(printf '%s\n' "${overrides[@]}" "--" "${keep[@]}")
  mkdir -p "$layout"
  if [[ ! -e $stamp || $(<"$stamp") != "$pins" ]]; then
    printf '%s' "$pins" >"$stamp"
  fi
  watch_file "$stamp"
  # nix-direnv only watches flake.nix/flake.lock; without this an edit to
  # devenv.nix silently reuses the stale cached shell.
  [[ -e devenv.nix ]] && watch_file devenv.nix

  export DEVENV_ROOT="${DEVENV_ROOT:-$PWD}"

  if ((${#overrides[@]})); then
    log_status "devenv_shared: $((${#overrides[@]} / 3)) input(s) on the system pin"
  else
    log_status "devenv_shared: nothing to share, using flake.lock"
  fi
  # devenv-nixpkgs (what a devenv flake's `nixpkgs` normally is) imports
  # nixpkgs with allowUnfree and allowUnsupportedSystem set, and projects lean
  # on that through `nixpkgs.legacyPackages` (pulse's Android SDK, for one).
  # Plain stable nixpkgs has no config, so grant the same two through the env
  # vars nixpkgs reads under --impure. The prefix keeps them out of the
  # exported shell. (devenv-nixpkgs' cudaSupport has no env var and is left
  # off: the stable cache doesn't carry CUDA builds anyway.)
  NIXPKGS_ALLOW_UNFREE=1 NIXPKGS_ALLOW_UNSUPPORTED_SYSTEM=1 \
    use flake . --impure "${overrides[@]}" "${extra[@]}"
}
