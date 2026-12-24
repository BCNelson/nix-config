#!/bin/sh
# Installs fam, the family cluster's command-line tool, in ~/.local/bin.
#   curl -fsSL @SERVER@/install.sh | sh
# For macOS, Linux and WSL. On Windows itself, use install.ps1.
set -eu
server=@SERVER@
os=$(uname -s | tr A-Z a-z)
case $(uname -m) in x86_64|amd64) arch=amd64 ;; arm64|aarch64) arch=arm64 ;; *) echo "fam: unsupported CPU $(uname -m)" >&2; exit 1 ;; esac
dir=${FAM_INSTALL_DIR:-$HOME/.local/bin}
mkdir -p "$dir"
curl -fsSL "$server/download/fam-$os-$arch" -o "$dir/fam.tmp"
chmod +x "$dir/fam.tmp" && mv "$dir/fam.tmp" "$dir/fam"
echo "Installed $dir/fam. Next: fam login"
case ":$PATH:" in *":$dir:"*) ;; *) echo "(It isn't on your PATH yet: open a new terminal, which on most systems adds it, or add $dir to your PATH.)" ;; esac
command -v git >/dev/null 2>&1 || echo "fam needs git too: install it with your system's package manager (https://git-scm.com/downloads)."
