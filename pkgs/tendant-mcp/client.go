package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

var errSignedOut = errors.New("not signed in to tendant (sessions last 30 days): ask the user to run `tendant-mcp login` in a terminal, then try again")

type client struct {
	url         string
	docPropose  string
	docProposal string
	sessionFile string
	http        *http.Client
}

type session struct {
	// The server it was issued by: a token is never sent anywhere else.
	URL       string    `json:"url"`
	Token     string    `json:"token"`
	Name      string    `json:"name"`
	ExpiresAt time.Time `json:"expiresAt"`
}

func clientFromEnv() (*client, error) {
	c := &client{
		url:         strings.TrimRight(os.Getenv("TENDANT_URL"), "/"),
		docPropose:  os.Getenv("TENDANT_DOC_PROPOSE"),
		docProposal: os.Getenv("TENDANT_DOC_PROPOSAL"),
		sessionFile: os.Getenv("TENDANT_SESSION_FILE"),
		http: &http.Client{
			Timeout: 30 * time.Second,
			// The API never redirects; following one could take the token elsewhere.
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
	if c.url == "" || c.docPropose == "" || c.docProposal == "" {
		return nil, errors.New("TENDANT_URL, TENDANT_DOC_PROPOSE and TENDANT_DOC_PROPOSAL must be set")
	}
	if c.sessionFile == "" {
		state := os.Getenv("XDG_STATE_HOME")
		if state == "" {
			home, err := os.UserHomeDir()
			if err != nil {
				return nil, err
			}
			state = filepath.Join(home, ".local", "state")
		}
		c.sessionFile = filepath.Join(state, "tendant-mcp", "session.json")
	}
	return c, nil
}

// loadSession reads the file on every call, so a new login needs no restart.
func (c *client) loadSession() (*session, error) {
	b, err := os.ReadFile(c.sessionFile)
	if errors.Is(err, os.ErrNotExist) {
		return nil, errSignedOut
	}
	if err != nil {
		return nil, err
	}
	var s session
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, fmt.Errorf("%s: %w", c.sessionFile, err)
	}
	if s.Token == "" || s.URL != c.url || !time.Now().Before(s.ExpiresAt) {
		return nil, errSignedOut
	}
	return &s, nil
}

func (c *client) saveSession(s *session) error {
	dir := filepath.Dir(c.sessionFile)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	// CreateTemp makes the file 0600.
	f, err := os.CreateTemp(dir, ".session-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err := json.NewEncoder(f).Encode(s); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), c.sessionFile)
}

// post sends JSON and returns the status and (bounded) body.
func (c *client) post(ctx context.Context, path, token string, in any) (int, []byte, error) {
	b, err := json.Marshal(in)
	if err != nil {
		return 0, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url+path, bytes.NewReader(b))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	return resp.StatusCode, body, err
}

// query runs one persisted document and decodes its data into out.
func (c *client) query(ctx context.Context, doc string, vars map[string]any, out any) error {
	s, err := c.loadSession()
	if err != nil {
		return err
	}
	status, body, err := c.post(ctx, "/graphql", s.Token, map[string]any{"documentId": doc, "variables": vars})
	if err != nil {
		return err
	}
	if status == http.StatusUnauthorized {
		return errSignedOut
	}
	var r struct {
		Data   json.RawMessage `json:"data"`
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
	}
	if err := json.Unmarshal(body, &r); err != nil {
		return fmt.Errorf("tendant answered HTTP %d without GraphQL", status)
	}
	if len(r.Errors) > 0 {
		return fmt.Errorf("tendant: %s", r.Errors[0].Message)
	}
	if status != http.StatusOK {
		return fmt.Errorf("tendant answered HTTP %d", status)
	}
	return json.Unmarshal(r.Data, out)
}
