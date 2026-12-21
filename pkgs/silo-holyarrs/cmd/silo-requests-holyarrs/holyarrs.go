package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// HolyArrs' API, as the owner key sees it. People are named by the subject
// of their OIDC sign-in, on asks (forOIDCSubject) and when their account is
// made or updated (ensurePerson); both need pkgs/holyarrs/key-for-person.patch
// until HolyArrs#2514 lands.
const (
	forOIDCSubject = "X-Holyarrs-For-Oidc-Subject"
	// The patch's answer when nobody signs in with that subject.
	notLinked = "no HolyArrs account is linked to that person"
)

type holyarrs struct {
	base, key string
	http      *http.Client
}

// apiError is a non-2xx answer: HolyArrs puts the reason in {"error": ...}.
type apiError struct {
	Status int
	Msg    string
}

func (e *apiError) Error() string { return fmt.Sprintf("HolyArrs: %s (%d)", e.Msg, e.Status) }

func (h *holyarrs) do(ctx context.Context, method, path string, hdr map[string]string, body, out any) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, strings.TrimRight(h.base, "/")+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("X-Api-Key", h.key)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	resp, err := h.http.Do(req)
	if err != nil {
		return fmt.Errorf("HolyArrs: %w", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return fmt.Errorf("HolyArrs: %w", err)
	}
	if resp.StatusCode/100 != 2 {
		var e struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(raw, &e) != nil || e.Error == "" {
			e.Error = strings.TrimSpace(string(raw))
			if len(e.Error) > 200 {
				e.Error = e.Error[:200]
			}
		}
		return &apiError{Status: resp.StatusCode, Msg: e.Error}
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(raw, out)
}

type askBody struct {
	ID      string `json:"id"`
	Kind    string `json:"kind"`
	Seasons []int  `json:"seasons,omitempty"`
	FourK   bool   `json:"four_k,omitempty"`
	Quality string `json:"quality,omitempty"`
}

type ask struct {
	ID         int64  `json:"id"`
	State      string `json:"state"` // asked, approved, turned_down, available
	StateLabel string `json:"state_label"`
	Note       string `json:"note"`
	Problem    string `json:"problem"`
	Step       *struct {
		Kind string `json:"kind"`
		Text string `json:"text"`
	} `json:"step"`
	Download *struct {
		Phase     string `json:"phase"`
		Downloads int    `json:"downloads"`
		Size      int64  `json:"size"`
		SizeLeft  int64  `json:"size_left"`
		ETA       int64  `json:"eta"`
	} `json:"download"`
}

// makeAsk asks as the person with OIDC subject sub, or as the key's owner
// when sub is "". A repeat of the same ask comes back as that ask.
func (h *holyarrs) makeAsk(ctx context.Context, sub string, b askBody) (ask, error) {
	var hdr map[string]string
	if sub != "" {
		hdr = map[string]string{forOIDCSubject: sub}
	}
	var out struct {
		Ask ask `json:"ask"`
	}
	err := h.do(ctx, http.MethodPost, "/api/v1/asks", hdr, b, &out)
	return out.Ask, err
}

// profile is what a person's HolyArrs account is set to. Silo decides who
// may ask, approves and counts requests, so a request reaches HolyArrs only
// once Silo has let it through: the person asks, is approved at once, and
// has no HolyArrs limit. Everyone is a member: nobody signs in to HolyArrs,
// so an admin role would only widen what the key must be allowed to do.
type profile struct {
	Name          string   `json:"name"`
	Role          string   `json:"role"`
	Perms         []string `json:"perms"`
	MaxRating     *string  `json:"max_rating,omitempty"`
	RatingCountry string   `json:"rating_country,omitempty"`
}

func profileFor(p person, fourK bool) profile {
	perms := []string{"ask", "auto_approve", "auto_approve_shows"}
	if fourK {
		perms = append(perms, "ask_four_k", "auto_approve_four_k")
	}
	rating := p.maxRating
	return profile{Name: p.name, Role: "member", Perms: perms, MaxRating: &rating, RatingCountry: "US"}
}

// ensurePerson makes or updates the HolyArrs account of the person with OIDC
// subject sub (pkgs/holyarrs/key-for-person.patch: PUT /api/v1/users/oidc:
// <sub>), then takes off their HolyArrs ask limit. The owner comes back
// unchanged. An age limit HolyArrs refuses (an unknown rating, or sign-in
// skipped on the local network) is left off rather than failing the ask.
func (h *holyarrs) ensurePerson(ctx context.Context, sub string, pr profile) error {
	var out struct {
		ID   int64  `json:"id"`
		Role string `json:"role"`
	}
	path := "/api/v1/users/oidc:" + url.PathEscape(sub)
	err := h.do(ctx, http.MethodPut, path, nil, pr, &out)
	var ae *apiError
	if errors.As(err, &ae) && ae.Status == http.StatusBadRequest && pr.MaxRating != nil && *pr.MaxRating != "" {
		pr.MaxRating = nil
		err = h.do(ctx, http.MethodPut, path, nil, pr, &out)
	}
	if err != nil {
		return err
	}
	if out.Role == "owner" {
		return nil
	}
	noLimit := 0
	return h.do(ctx, http.MethodPut, "/api/v1/ask-limits/"+strconv.FormatInt(out.ID, 10), nil,
		map[string]*int{"movies_per_week": &noLimit, "shows_per_week": &noLimit, "music_per_week": &noLimit}, nil)
}

// getAsk reads an ask as the owner, which includes its download progress.
func (h *holyarrs) getAsk(ctx context.Context, id string) (ask, error) {
	var out ask
	err := h.do(ctx, http.MethodGet, "/api/v1/asks/"+id, nil, nil, &out)
	return out, err
}

type askLine struct {
	ID    string `json:"id"`
	Name  string `json:"name"`
	Extra bool   `json:"extra"`
}

// askLines are the lines (quality choices) people may ask for, by kind.
func (h *holyarrs) askLines(ctx context.Context) (map[string][]askLine, error) {
	var out struct {
		Qualities map[string][]askLine `json:"qualities"`
	}
	err := h.do(ctx, http.MethodGet, "/api/v1/settings/asks", nil, nil, &out)
	return out.Qualities, err
}

func (h *holyarrs) health(ctx context.Context) (string, error) {
	var out struct {
		OK      bool   `json:"ok"`
		Version string `json:"version"`
	}
	if err := h.do(ctx, http.MethodGet, "/api/v1/health", nil, nil, &out); err != nil {
		return "", err
	}
	if !out.OK {
		return out.Version, errors.New("HolyArrs says it is not healthy")
	}
	return out.Version, nil
}

func newHolyArrs(base, key string) *holyarrs {
	return &holyarrs{base: base, key: key, http: &http.Client{Timeout: 30 * time.Second}}
}
