package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// silo reads who a requester is: the OIDC subject their Silo account signs
// in with, which is how HolyArrs knows the same person (both sign people in
// through one identity provider that gives each person one subject in every
// app, authentik's user_uuid), plus what their HolyArrs account is made
// from: the username and the main profile's age limit. Silo hands request
// plugins only the account id, so this reads the account with an admin key.
// The admin:users scope does not cover identities, so the key is a full
// admin one; a Silo plugin already runs as Silo's own user, unsandboxed, so
// it adds little.
type silo struct {
	base, key, issuer string
	http              *http.Client
	now               func() time.Time

	mu    sync.Mutex
	cache map[int64]personEntry
}

// person is a Silo account as HolyArrs is told about it. sub is "" for an
// account with no sign-in identity at the issuer (a local-only account).
type person struct {
	sub, name string
	// maxRating is the main profile's content-rating cap, "" for none.
	maxRating string
}

type personEntry struct {
	person
	at time.Time
}

// A person is read again after a while, so a changed tier reaches HolyArrs;
// one with no identity sooner, so someone who signs in through the
// provider for the first time is not refused for long.
const (
	foundFor   = 10 * time.Minute
	missingFor = time.Minute
)

func newSilo(base, key, issuer string) *silo {
	return &silo{
		base: strings.TrimRight(base, "/"), key: key, issuer: issuer,
		http: &http.Client{Timeout: 15 * time.Second}, now: time.Now,
		cache: map[int64]personEntry{},
	}
}

var errUnconfigured = errors.New("set Silo's address, admin API key and the OIDC issuer in this plugin's settings")

// person reads Silo account id.
func (s *silo) person(ctx context.Context, id int64) (person, error) {
	if s == nil || s.key == "" || s.issuer == "" {
		return person{}, errUnconfigured
	}
	now := s.now()
	s.mu.Lock()
	e, ok := s.cache[id]
	s.mu.Unlock()
	if ok && (e.sub != "" && now.Sub(e.at) < foundFor || e.sub == "" && now.Sub(e.at) < missingFor) {
		return e.person, nil
	}
	p, err := s.lookup(ctx, id)
	if err != nil {
		return person{}, err
	}
	s.mu.Lock()
	s.cache[id] = personEntry{p, now}
	s.mu.Unlock()
	return p, nil
}

func (s *silo) lookup(ctx context.Context, id int64) (person, error) {
	user := "/api/v2/admin/users/" + strconv.FormatInt(id, 10)
	var ids struct {
		Items []struct {
			ExternalSubject string `json:"external_subject"`
		} `json:"items"`
	}
	if found, err := s.get(ctx, user+"/identities", &ids); err != nil || !found {
		return person{}, err
	}
	var p person
	// external_subject is "<issuer>|<sub>" for OIDC.
	for _, it := range ids.Items {
		iss, sub, ok := strings.Cut(it.ExternalSubject, "|")
		if ok && strings.TrimRight(iss, "/") == strings.TrimRight(s.issuer, "/") && sub != "" {
			p.sub = sub
			break
		}
	}
	if p.sub == "" {
		return p, nil
	}
	var u struct {
		Username string `json:"username"`
	}
	if _, err := s.get(ctx, user, &u); err != nil {
		return person{}, err
	}
	p.name = u.Username
	// The list leaves out the limits; the main profile's own read has them.
	var profiles struct {
		Items []struct {
			ID        string `json:"id"`
			IsPrimary bool   `json:"is_primary"`
		} `json:"items"`
	}
	if _, err := s.get(ctx, user+"/profiles", &profiles); err != nil {
		return person{}, err
	}
	for _, pr := range profiles.Items {
		if !pr.IsPrimary {
			continue
		}
		var full struct {
			MaxContentRating string `json:"max_content_rating"`
		}
		if _, err := s.get(ctx, user+"/profiles/"+url.PathEscape(pr.ID), &full); err != nil {
			return person{}, err
		}
		p.maxRating = strings.TrimSpace(full.MaxContentRating)
	}
	return p, nil
}

// get reads one Silo admin answer into out; found is false for a 404.
func (s *silo) get(ctx context.Context, path string, out any) (found bool, err error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.base+path, nil)
	if err != nil {
		return false, err
	}
	req.Header.Set("Authorization", "Bearer "+s.key)
	req.Header.Set("Accept", "application/json")
	resp, err := s.http.Do(req)
	if err != nil {
		return false, fmt.Errorf("Silo: %w", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return false, fmt.Errorf("Silo: %w", err)
	}
	if resp.StatusCode == http.StatusNotFound {
		return false, nil
	}
	if resp.StatusCode/100 != 2 {
		return false, fmt.Errorf("Silo %s: status %d", path, resp.StatusCode)
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return false, fmt.Errorf("Silo %s: %w", path, err)
	}
	return true, nil
}
