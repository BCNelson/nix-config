# User-wide agent skills, installed for every agent from this one list -- the
# skills counterpart of ../mcp. Add a skill here as a directory (SKILL.md plus
# any scripts) and list it below; never set programs.<agent>.skills directly.
#
# The directory name must equal the SKILL.md frontmatter `name`: that is the
# Agent Skills convention, and Antigravity and pi key skills on it.
{ lib, ... }:
let
  skills = lib.genAttrs [
    "init-devenv"
    "pr-respond"
  ] (name: ./${name});
in
{
  # Claude Code reads only ~/.claude/skills.
  programs.claude-code.skills = skills;

  # ~/.agents/skills is the cross-agent location: Codex, pi, opencode and
  # Antigravity (agy, since 1.5.x) all scan it. Not
  # programs.antigravity-cli.skills: that module writes
  # ~/.gemini/antigravity-cli/skills, which agy never reads (its global
  # customizations live under ~/.gemini/config, see ../herdr).
  home.file = lib.mapAttrs' (
    name: source: lib.nameValuePair ".agents/skills/${name}" { inherit source; }
  ) skills;
}
