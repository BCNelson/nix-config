// Package install holds the scripts famd serves to install the fam CLI:
// /install.sh (macOS, Linux, WSL) and /install.ps1 (Windows). Both fetch the
// right build from famd's /download/ and say what to do next.
package install

import (
	_ "embed"
	"strings"
)

//go:embed install.sh
var sh string

//go:embed install.ps1
var ps1 string

const serverPlaceholder = "@SERVER@"

// Shell is install.sh for the famd at server.
func Shell(server string) string { return fill(sh, server) }

// PowerShell is install.ps1 for the famd at server. Windows PowerShell 5.1
// (what every Windows 10 and 11 has) runs it as well as PowerShell 7.
func PowerShell(server string) string {
	// CRLF: Windows tools reading a saved copy expect it; iex doesn't mind.
	return strings.ReplaceAll(fill(ps1, server), "\n", "\r\n")
}

func fill(script, server string) string {
	return strings.ReplaceAll(script, serverPlaceholder, strings.TrimRight(server, "/"))
}
