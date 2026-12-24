// Package docs holds what family members and their agents read: the
// platform guide (served by the MCP server, and each new repository's
// AGENTS.md) and the starter repository `fam new` creates.
package docs

import "embed"

//go:embed guide.md
var Guide string

//go:embed all:template
var Template embed.FS
