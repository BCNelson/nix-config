package main

import (
	"context"
	"errors"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type proposeIn struct {
	Title   string `json:"title" jsonschema:"what should be done, in one line, e.g. Renew the car registration"`
	Details string `json:"details,omitempty" jsonschema:"everything needed to act on it later, as Markdown: background, links, dates and deadlines, what was already tried. The reader has not seen this conversation"`
	Key     string `json:"key,omitempty" jsonschema:"any string (at most 100 bytes) naming this proposal. Sending the same key again returns the first proposal instead of making another, so a call that failed or timed out can be repeated"`
}

type taskOut struct {
	ID    string `json:"id"`
	State string `json:"state"`
	URL   string `json:"url"`
}

type proposalOut struct {
	ID      string   `json:"id"`
	URL     string   `json:"url"`
	State   string   `json:"state"`
	Outcome string   `json:"outcome,omitempty"`
	Task    *taskOut `json:"task,omitempty"`
}

type getIn struct {
	ID string `json:"id" jsonschema:"the id propose returned"`
}

func newServer(c *client) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "tendant", Version: "0.1.0"}, &mcp.ServerOptions{
		Instructions: "tendant keeps the household's tasks. Use propose to hand it something to be done later or by someone else, when the user asks for that or agrees to it. Proposals are sent in the user's own name.",
	})
	no := false
	mcp.AddTool(s, &mcp.Tool{
		Name:        "propose",
		Description: "Send tendant something that should be done, looked into or decided, in the user's own name. tendant's triage turns it into a task for a person or one of its agents. One proposal per thing to do. Never include passwords or other secrets.",
		Annotations: &mcp.ToolAnnotations{DestructiveHint: &no, OpenWorldHint: &no},
	}, c.propose)
	mcp.AddTool(s, &mcp.Tool{
		Name:        "get_proposal",
		Description: "What became of a proposal sent with propose: its state, triage's outcome, and the task it became (id, state and link). Triage takes a minute or so.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true, OpenWorldHint: &no},
	}, c.getProposal)
	return s
}

func (c *client) propose(ctx context.Context, _ *mcp.CallToolRequest, in proposeIn) (*mcp.CallToolResult, proposalOut, error) {
	// tendant takes the first line of the text as the title.
	title := strings.Join(strings.Fields(in.Title), " ")
	if title == "" {
		return nil, proposalOut{}, errors.New("give the proposal a title")
	}
	if len(in.Key) > 100 {
		return nil, proposalOut{}, errors.New("key: at most 100 bytes")
	}
	text := title
	if d := strings.TrimSpace(in.Details); d != "" {
		text += "\n\n" + d
	}
	key := in.Key
	if key == "" {
		key = randomToken()
	}
	var out struct {
		Propose struct{ ID, State string }
	}
	err := c.query(ctx, c.docPropose, map[string]any{"text": text, "parentId": nil, "idempotencyKey": "tendant-mcp:" + key}, &out)
	if err != nil {
		return nil, proposalOut{}, err
	}
	return nil, proposalOut{ID: out.Propose.ID, State: out.Propose.State, URL: c.url + "/proposals/" + out.Propose.ID}, nil
}

// getProposal passes on ids, states and links only. The session can read
// everything its owner can, private chats included, and what a tool returns
// goes to a hosted model; chats are to stay on local ones. So: only proposals
// of the kind propose makes, no title of the task one was merged into, and no
// outcome reason, which may quote that task.
func (c *client) getProposal(ctx context.Context, _ *mcp.CallToolRequest, in getIn) (*mcp.CallToolResult, proposalOut, error) {
	var out struct {
		Proposal *struct {
			ID, State, SourceKind string
			Outcome               *string
			OutcomeTask           *struct{ ID, State string }
		}
	}
	if err := c.query(ctx, c.docProposal, map[string]any{"id": in.ID}, &out); err != nil {
		return nil, proposalOut{}, err
	}
	p := out.Proposal
	if p == nil || !strings.EqualFold(p.SourceKind, "request") {
		return nil, proposalOut{}, errors.New("no such proposal")
	}
	r := proposalOut{ID: p.ID, State: p.State, URL: c.url + "/proposals/" + p.ID}
	if p.Outcome != nil {
		r.Outcome = *p.Outcome
	}
	if t := p.OutcomeTask; t != nil {
		r.Task = &taskOut{ID: t.ID, State: t.State, URL: c.url + "/tasks/" + t.ID}
	}
	return nil, r, nil
}
