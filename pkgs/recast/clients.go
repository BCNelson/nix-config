package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

type api struct {
	base   string
	header func() (http.Header, error)
	hc     *http.Client
	// every is the least time between two requests; 0 doesn't pace.
	every time.Duration
	mu    sync.Mutex
	next  time.Time
}

func sleep(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		return ctx.Err()
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// turn waits for this request's place in the pace.
func (a *api) turn(ctx context.Context) error {
	a.mu.Lock()
	now := time.Now()
	at := a.next
	if at.Before(now) {
		at = now
	}
	a.next = at.Add(a.every)
	a.mu.Unlock()
	return sleep(ctx, at.Sub(now))
}

// send does the request, and again when told to come back later.
func (a *api) send(req *http.Request) (*http.Response, error) {
	for try := 1; ; try++ {
		if err := a.turn(req.Context()); err != nil {
			return nil, err
		}
		if try > 1 && req.GetBody != nil {
			body, err := req.GetBody()
			if err != nil {
				return nil, err
			}
			req.Body = body
		}
		resp, err := a.hc.Do(req)
		if err != nil || resp.StatusCode != http.StatusTooManyRequests || try == 5 {
			return resp, err
		}
		resp.Body.Close()
		wait, err := strconv.Atoi(resp.Header.Get("Retry-After"))
		if err != nil || wait < 1 {
			wait = 1
		}
		if err := sleep(req.Context(), time.Duration(min(wait, 60))*time.Second); err != nil {
			return nil, err
		}
	}
}

func newAPI(base string, header func() (http.Header, error)) *api {
	return &api{base: strings.TrimRight(base, "/"), header: header, hc: &http.Client{Timeout: 60 * time.Second}}
}

// keyHeader reads the key on every call: both apps' provisioners may replace
// it while we run.
func keyHeader(file, name, prefix string) func() (http.Header, error) {
	return func() (http.Header, error) {
		raw, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		return http.Header{name: {prefix + strings.TrimSpace(string(raw))}}, nil
	}
}

func (a *api) do(ctx context.Context, method, path string, extra http.Header, body io.Reader, out any) error {
	req, err := http.NewRequestWithContext(ctx, method, a.base+path, body)
	if err != nil {
		return err
	}
	if a.header != nil {
		h, err := a.header()
		if err != nil {
			return err
		}
		for k, v := range h {
			req.Header[http.CanonicalHeaderKey(k)] = v
		}
	}
	for k, v := range extra {
		req.Header[http.CanonicalHeaderKey(k)] = v
	}
	resp, err := a.send(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode >= 300 {
		return fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, tail(string(raw), 300))
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return fmt.Errorf("%s %s: %w", method, path, err)
	}
	return nil
}

func (a *api) json(ctx context.Context, method, path string, extra http.Header, body, out any) error {
	raw, err := json.Marshal(body)
	if err != nil {
		return err
	}
	h := http.Header{"Content-Type": {"application/json"}}
	for k, v := range extra {
		h[k] = v
	}
	return a.do(ctx, method, path, h, bytes.NewReader(raw), out)
}

// qBittorrent.

type qbit struct{ *api }

func (q qbit) torrents(ctx context.Context) ([]Torrent, error) {
	var ts []Torrent
	err := q.do(ctx, "GET", "/api/v2/torrents/info", nil, nil, &ts)
	return ts, err
}

// files are the torrent's files, as absolute paths.
func (q qbit) files(ctx context.Context, t Torrent) ([]string, error) {
	var fs []struct {
		Name string `json:"name"`
	}
	if err := q.do(ctx, "GET", "/api/v2/torrents/files?hash="+url.QueryEscape(t.Hash), nil, nil, &fs); err != nil {
		return nil, err
	}
	var out []string
	for _, f := range fs {
		if filepath.IsLocal(f.Name) {
			out = append(out, filepath.Join(t.SavePath, f.Name))
		}
	}
	return out, nil
}

func (q qbit) delete(ctx context.Context, hash string) error {
	form := url.Values{"hashes": {hash}, "deleteFiles": {"true"}}
	return q.do(ctx, "POST", "/api/v2/torrents/delete",
		http.Header{"Content-Type": {"application/x-www-form-urlencoded"}}, strings.NewReader(form.Encode()), nil)
}

// HolyArrs. Some of its answers are untagged Go structs, hence the
// capitalised names (Go's decoder ignores case).

type holyarrs struct{ *api }

// imported are the torrents (by lower-case hash) whose import is done.
func (h holyarrs) imported(ctx context.Context) (map[string]bool, error) {
	var ds struct {
		Downloads []struct {
			ID         int64
			ExternalID string
			State      string
		} `json:"downloads"`
	}
	if err := h.do(ctx, "GET", "/api/v1/downloads?limit=500", nil, nil, &ds); err != nil {
		return nil, err
	}
	var is struct {
		Imports []struct {
			DownloadID *int64
			State      string
		} `json:"imports"`
	}
	if err := h.do(ctx, "GET", "/api/v1/imports?limit=500", nil, nil, &is); err != nil {
		return nil, err
	}
	// Newest first: only a download's latest import counts.
	latest := map[int64]string{}
	for _, i := range is.Imports {
		if i.DownloadID != nil {
			if _, seen := latest[*i.DownloadID]; !seen {
				latest[*i.DownloadID] = i.State
			}
		}
	}
	out := map[string]bool{}
	for _, d := range ds.Downloads {
		if latest[d.ID] == "done" && d.ExternalID != "" {
			out[strings.ToLower(d.ExternalID)] = true
		}
	}
	return out, nil
}

type libraryFile struct{ TitleID, FileID int64 }

// find looks a library file up by path. HolyArrs has no such route, so this
// walks the titles; it runs once per swap.
func (h holyarrs) find(ctx context.Context, path string) (libraryFile, error) {
	var ts struct {
		Titles []struct {
			ID   int64  `json:"id"`
			Kind string `json:"kind"`
		} `json:"titles"`
	}
	if err := h.do(ctx, "GET", "/api/v1/titles?brief", nil, nil, &ts); err != nil {
		return libraryFile{}, err
	}
	for _, t := range ts.Titles {
		if t.Kind == "artist" {
			continue
		}
		var c struct {
			Files []struct {
				ID           int64
				VersionID    int64
				RelativePath string
			} `json:"files"`
			Versions []struct {
				ID         int64  `json:"id"`
				FolderPath string `json:"folder_path"`
			} `json:"versions"`
		}
		if err := h.do(ctx, "GET", fmt.Sprintf("/api/v1/titles/%d/copies", t.ID), nil, nil, &c); err != nil {
			return libraryFile{}, err
		}
		for _, v := range c.Versions {
			if v.FolderPath == "" || !strings.HasPrefix(path, strings.TrimRight(v.FolderPath, "/")+"/") {
				continue
			}
			for _, f := range c.Files {
				if f.VersionID == v.ID && filepath.Join(v.FolderPath, f.RelativePath) == path {
					return libraryFile{t.ID, f.ID}, nil
				}
			}
		}
	}
	return libraryFile{}, fmt.Errorf("HolyArrs doesn't know %s", path)
}

// protect keeps HolyArrs from replacing the file, which a downscale would
// otherwise invite it to.
func (h holyarrs) protect(ctx context.Context, f libraryFile) error {
	return h.json(ctx, "PUT", fmt.Sprintf("/api/v1/titles/%d/files/%d/choices", f.TitleID, f.FileID), nil,
		map[string]bool{"protected": true}, nil)
}

func (h holyarrs) rescan(ctx context.Context, f libraryFile) error {
	return h.do(ctx, "POST", fmt.Sprintf("/api/v1/titles/%d/rescan", f.TitleID), nil, nil, nil)
}

// Silo.

type silo struct{ *api }

type siloTitle struct {
	ID    string   `json:"id"`
	Kind  string   `json:"kind"` // movie, series
	Title string   `json:"title"`
	Tags  []string `json:"tags"`
}

type siloItem struct {
	ContentID string `json:"content_id"`
	Type      string `json:"type"`
	Title     string `json:"title"`
	SeriesID  string `json:"series_id"`
	Versions  []struct {
		FilePath string `json:"file_path"`
	} `json:"versions"`
}

func (s silo) items(ctx context.Context, query url.Values) ([]siloItem, error) {
	query.Set("limit", "200")
	var all []siloItem
	for {
		var page struct {
			Items []siloItem `json:"items"`
			Page  struct {
				NextCursor string `json:"next_cursor"`
			} `json:"page"`
		}
		if err := s.do(ctx, "GET", "/api/v2/admin/catalog/items?"+query.Encode(), nil, nil, &page); err != nil {
			return nil, err
		}
		all = append(all, page.Items...)
		if page.Page.NextCursor == "" {
			return all, nil
		}
		query.Set("cursor", page.Page.NextCursor)
	}
}

// profile is the header that reads as the account's main profile; tags are
// only shown to a profile that may edit them.
func (s silo) profile(ctx context.Context) (http.Header, error) {
	var ps struct {
		Items []struct {
			ID        string `json:"id"`
			IsPrimary bool   `json:"is_primary"`
		} `json:"items"`
	}
	if err := s.do(ctx, "GET", "/api/v2/profiles", nil, nil, &ps); err != nil {
		return nil, err
	}
	for _, p := range ps.Items {
		if p.IsPrimary {
			return http.Header{"X-Profile-Id": {p.ID}}, nil
		}
	}
	return nil, fmt.Errorf("the key's Silo account has no main profile")
}

// catalog maps each library file to its title, tags included.
func (s silo) catalog(ctx context.Context) (map[string]*siloTitle, error) {
	items, err := s.items(ctx, url.Values{"include_file_paths": {"true"}})
	if err != nil {
		return nil, err
	}
	prof, err := s.profile(ctx)
	if err != nil {
		return nil, err
	}
	// Most of the time nothing is tagged, and one request says so.
	var used struct {
		Items []struct {
			Tag string `json:"tag"`
		} `json:"items"`
	}
	if err := s.do(ctx, "GET", "/api/v2/catalog/custom-tags", prof, nil, &used); err != nil {
		return nil, err
	}
	anyTags := false
	for _, t := range used.Items {
		anyTags = anyTags || t.Tag == tagKeep || t.Tag == tagShrink || t.Tag == tagRarely
	}
	titles := map[string]*siloTitle{}
	for _, i := range items {
		if i.Type != "movie" && i.Type != "series" {
			continue
		}
		t := &siloTitle{ID: i.ContentID, Kind: i.Type, Title: i.Title}
		if anyTags {
			if t.Tags, err = s.tags(ctx, prof, t.ID); err != nil {
				return nil, err
			}
		}
		titles[i.ContentID] = t
	}
	out := map[string]*siloTitle{}
	for _, i := range items {
		id := i.ContentID
		if i.Type == "episode" {
			id = i.SeriesID
		}
		if t := titles[id]; t != nil {
			for _, v := range i.Versions {
				out[v.FilePath] = t
			}
		}
	}
	return out, nil
}

func (s silo) tags(ctx context.Context, prof http.Header, id string) ([]string, error) {
	var d struct {
		// Absent for a viewer who may not edit: then "no keep tag" would be
		// a guess.
		CustomTags *[]string `json:"custom_tags"`
	}
	if err := s.do(ctx, "GET", "/api/v2/catalog/items/"+url.PathEscape(id), prof, nil, &d); err != nil {
		return nil, err
	}
	if d.CustomTags == nil {
		return nil, fmt.Errorf("Silo doesn't show %s's tags to this key", id)
	}
	return *d.CustomTags, nil
}

// playing are the files of every title being watched, all versions: a player
// may switch.
func (s silo) playing(ctx context.Context) (map[string]bool, error) {
	var ss struct {
		Items []struct {
			MediaItemID string `json:"media_item_id"`
		} `json:"items"`
	}
	if err := s.do(ctx, "GET", "/api/v2/admin/sessions", nil, nil, &ss); err != nil {
		return nil, err
	}
	q := url.Values{"include_file_paths": {"true"}}
	for _, i := range ss.Items {
		if i.MediaItemID != "" {
			q.Add("content_ids", i.MediaItemID)
		}
	}
	out := map[string]bool{}
	if !q.Has("content_ids") {
		return out, nil
	}
	items, err := s.items(ctx, q)
	for _, i := range items {
		for _, v := range i.Versions {
			out[v.FilePath] = true
		}
	}
	return out, err
}

func (s silo) scan(ctx context.Context, path string) error {
	return s.json(ctx, "POST", "/api/v2/scan", nil, map[string]string{"path": path}, nil)
}
