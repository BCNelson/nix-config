// Command tendant-mcp lets coding agents send proposals to tendant, the
// household task agent. It is a thin MCP (stdio) front for tendant's GraphQL
// API, signed in as one person:
//
//	tendant-mcp login   sign in through the browser and keep the session
//	tendant-mcp serve   the MCP server (default)
//
// Environment:
//
//	TENDANT_URL             base URL, e.g. https://tendant.nel.family
//	TENDANT_DOC_PROPOSE     sha256 of the web client's Propose document
//	TENDANT_DOC_PROPOSAL    sha256 of its ProposalTrace document
//	TENDANT_SESSION_FILE    default $XDG_STATE_HOME/tendant-mcp/session.json
//
// tendant only runs GraphQL documents its own clients ship (trusted
// documents), so this sends their ids rather than query text.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("tendant-mcp: ")
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	c, err := clientFromEnv()
	if err != nil {
		log.Fatal(err)
	}
	cmd := "serve"
	if len(os.Args) > 1 {
		cmd = os.Args[1]
	}
	switch cmd {
	case "login":
		s, err := c.login(ctx, openBrowser)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Printf("Signed in to %s as %s until %s.\n", c.url, s.Name, s.ExpiresAt.Local().Format(time.DateOnly))
	case "serve":
		if err := newServer(c).Run(ctx, &mcp.StdioTransport{}); err != nil && ctx.Err() == nil {
			log.Fatal(err)
		}
	default:
		log.Fatalf("unknown command %q: use login or serve", cmd)
	}
}
