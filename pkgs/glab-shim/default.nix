{ symlinkJoin
, makeWrapper
, glab
, jq
, coreutils
, gawk
, gnugrep
, gnused
, procps
, lib
}:

# glab with Redo's glab-shim in front of it.
#
# GitLab runs a mergeability check (UserMergeToRef on Gitaly) every time an
# `unchecked` MR is read through GET projects/:id/merge_requests/:iid. The shim
# answers `glab mr view` and single-MR `glab api` reads from the MR *list*
# endpoint instead, which skips that check, and execs the real glab for
# everything else. See ./UPSTREAM-README.md for what it rewrites and its gaps.
#
# Upstream installs it on Macs by dropping a copy in /usr/local/redo/bin and
# editing /etc/zshenv, /etc/zshrc, /etc/zlogin and /etc/profile so that dir
# wins on PATH. None of that is needed here: this package *is* the `glab` in
# the home-manager profile, so every shell, agent and editor that finds glab
# finds the shim, and the real binary is pinned by store path rather than
# searched for on PATH. Shell completions and man pages come from glab as-is.
#
# Opt out per command with GLAB_SHIM_OFF=1, or call ${glab}/bin/glab directly;
# to drop it entirely, put pkgs.glab back in home-manager/_mixins/work/redo.nix.
symlinkJoin {
  name = "glab-shim-${glab.version}";
  inherit (glab) version;
  paths = [ glab ];
  nativeBuildInputs = [ makeWrapper ];
  postBuild = ''
    rm $out/bin/glab
    install -m 755 ${./glab-shim.sh} $out/bin/.glab-shim
    patchShebangs $out/bin/.glab-shim
    # --set-default keeps GLAB_SHIM_REAL / GLAB_SHIM_JQ overridable. The
    # helpers go at the *end* of PATH so the real glab (which inherits this
    # PATH via exec) still sees the user's git, editor and pager first.
    makeWrapper $out/bin/.glab-shim $out/bin/glab \
      --set-default GLAB_SHIM_REAL ${glab}/bin/glab \
      --set-default GLAB_SHIM_JQ ${jq}/bin/jq \
      --suffix PATH : ${lib.makeBinPath [ coreutils gawk gnugrep gnused procps ]}
  '';
  meta = glab.meta // {
    description = "glab behind Redo's glab-shim (MR reads via the list endpoint)";
    mainProgram = "glab";
  };
}
