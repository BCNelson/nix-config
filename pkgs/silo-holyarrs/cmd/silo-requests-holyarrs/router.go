package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	pluginv1 "github.com/Silo-Server/silo-plugin-sdk/pkg/pluginproto/silo/plugin/v1"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// What to do with a request from someone HolyArrs does not know.
const (
	unlinkedFail  = "fail"  // the target fails, saying why
	unlinkedOwner = "owner" // asked as the owner (the key's own account)
)

type router struct {
	pluginv1.UnimplementedRequestRouterServer
	silo atomic.Pointer[silo]
	now  func() time.Time

	mu     sync.Mutex
	synced map[string]syncEntry // by OIDC subject
}

type syncEntry struct {
	mark string
	at   time.Time
}

// syncEvery is how long an account just brought up to date is trusted to
// stay so; a changed Silo profile is sent at once.
const syncEvery = 10 * time.Minute

type connection struct {
	id         string
	holyarrs   *holyarrs
	supports4K bool
	unlinked   string
	quality    string
}

func connectionFrom(c *pluginv1.RouterConnection) connection {
	out := connection{id: c.GetId(), holyarrs: newHolyArrs(c.GetBaseUrl(), c.GetApiKey()), unlinked: unlinkedFail}
	cfg := c.GetConfig().AsMap()
	if v, ok := cfg["supports_4k"].(bool); ok {
		out.supports4K = v
	}
	if v, ok := cfg["unlinked"].(string); ok && v != "" {
		out.unlinked = v
	}
	if v, ok := cfg["quality"].(string); ok {
		out.quality = strings.TrimSpace(v)
	}
	return out
}

// askFor is what HolyArrs is asked for one Silo request. HolyArrs takes a
// movie by TMDB id and a show by TMDB, TVDB or IMDb id; TMDB comes first
// because Silo numbers seasons as TMDB does.
func askFor(d *pluginv1.RequestDescriptor) (askBody, error) {
	ids := d.GetExternalIds()
	switch d.GetMediaType() {
	case "movie":
		if v := ids["tmdb"]; v != "" {
			return askBody{ID: "tmdb:" + v, Kind: "movie"}, nil
		}
		return askBody{}, errors.New("HolyArrs takes movies by TMDB id, and this one has none")
	case "series":
		b := askBody{Kind: "show"}
		for _, k := range []string{"tmdb", "tvdb", "imdb"} {
			if v := ids[k]; v != "" {
				b.ID = k + ":" + v
				break
			}
		}
		if b.ID == "" {
			return askBody{}, errors.New("this series has no TMDB, TVDB or IMDb id")
		}
		for _, s := range d.GetSeasons() {
			b.Seasons = append(b.Seasons, int(s))
		}
		return b, nil
	}
	return askBody{}, fmt.Errorf("HolyArrs does not take %q requests here", d.GetMediaType())
}

// Fulfill makes one HolyArrs ask per quality, in the requester's own name:
// their HolyArrs account is made (or brought up to date) from their Silo
// account first, so they never need to sign in to HolyArrs. HolyArrs takes
// movies and shows alike, so it is one connection; with routes, Silo hands
// over only the chosen one anyway.
func (r *router) Fulfill(ctx context.Context, req *pluginv1.FulfillRequest) (*pluginv1.FulfillResponse, error) {
	if len(req.GetConnections()) == 0 {
		return &pluginv1.FulfillResponse{Message: "no HolyArrs connection"}, nil
	}
	conn := connectionFrom(req.GetConnections()[0])
	base, err := askFor(req.GetRequest())
	if err != nil {
		return &pluginv1.FulfillResponse{Message: err.Error()}, nil
	}
	p, err := r.silo.Load().person(ctx, req.GetRequest().GetRequesterUserId())
	if err == nil && p.sub != "" {
		err = r.ensure(ctx, conn, p)
	}
	if err != nil {
		// Silo tries a failed fulfilment again later.
		return &pluginv1.FulfillResponse{Message: err.Error()}, nil
	}
	sub := p.sub
	out := &pluginv1.FulfillResponse{}
	for _, q := range req.GetQualities() {
		if q.GetIs4K() && !conn.supports4K {
			continue
		}
		b := base
		if q.GetIs4K() {
			b.FourK = true
		} else {
			b.Quality = conn.quality
		}
		t := &pluginv1.FulfillmentTarget{Quality: q.GetId(), ConnectionId: conn.id}
		a, err := r.ask(ctx, conn, sub, b)
		if err != nil {
			t.Status, t.Message = "failed", err.Error()
		} else {
			st := statusOf(a, r.now())
			t.ExternalId = strconv.FormatInt(a.ID, 10)
			t.Status, t.ExternalStatus, t.Message = st.GetStatus(), st.GetExternalStatus(), st.GetMessage()
		}
		out.Targets = append(out.Targets, t)
	}
	if len(out.Targets) == 0 {
		out.Message = "this HolyArrs connection takes no 4K requests"
	}
	return out, nil
}

// ensure brings the person's HolyArrs account in line with their Silo one,
// at most every syncEvery for an unchanged profile.
func (r *router) ensure(ctx context.Context, conn connection, p person) error {
	pr := profileFor(p, conn.supports4K)
	raw, _ := json.Marshal(pr)
	mark := conn.holyarrs.base + "\x00" + string(raw)
	now := r.now()
	r.mu.Lock()
	e, ok := r.synced[p.sub]
	r.mu.Unlock()
	if ok && e.mark == mark && now.Sub(e.at) < syncEvery {
		return nil
	}
	if err := conn.holyarrs.ensurePerson(ctx, p.sub, pr); err != nil {
		return fmt.Errorf("making your HolyArrs account: %w", err)
	}
	r.mu.Lock()
	if r.synced == nil {
		r.synced = map[string]syncEntry{}
	}
	r.synced[p.sub] = syncEntry{mark, now}
	r.mu.Unlock()
	return nil
}

// ask asks as the person with subject sub. Someone without one (a Silo
// account with no sign-in through the provider) is asked for as the owner
// only when the connection says so.
func (r *router) ask(ctx context.Context, conn connection, sub string, b askBody) (ask, error) {
	if sub != "" {
		a, err := conn.holyarrs.makeAsk(ctx, sub, b)
		var ae *apiError
		if !errors.As(err, &ae) || ae.Status != http.StatusForbidden || !strings.Contains(ae.Msg, notLinked) {
			return a, err
		}
	}
	if conn.unlinked != unlinkedOwner {
		return ask{}, errors.New("your Silo account doesn't sign in through the shared sign-in, so HolyArrs can't tell who you are")
	}
	return conn.holyarrs.makeAsk(ctx, "", b)
}

// statusOf puts an ask in Silo's terms. Approved asks still searching or
// waiting for a release count as queued.
func statusOf(a ask, now time.Time) *pluginv1.TargetStatus {
	st := &pluginv1.TargetStatus{ExternalStatus: a.StateLabel}
	switch a.State {
	case "available":
		st.Status = "completed"
	case "turned_down":
		st.Status, st.Message = "failed", "Turned down in HolyArrs"
		if a.Note != "" {
			st.Message += ": " + a.Note
		}
	case "approved":
		st.Status = "queued"
		if a.Step != nil {
			switch a.Step.Kind {
			case "downloading", "importing":
				st.Status = "downloading"
			}
			st.Message = a.Step.Text
		}
		if a.Problem != "" {
			st.Message = a.Problem
		}
		st.Progress = progressOf(a, now)
		if st.Progress != nil {
			st.Status = "downloading"
		}
	default: // asked: waiting for someone in HolyArrs to approve it
		st.Status = "queued"
	}
	return st
}

// HolyArrs' download phases, by the names Silo uses.
var phases = map[string]string{
	"waiting":           "queued",
	"downloading":       "downloading",
	"stalled":           "stalled",
	"paused":            "paused",
	"waiting_to_import": "importing",
	"importing":         "importing",
	"needs_a_decision":  "import_blocked",
	"import_refused":    "import_blocked",
}

func progressOf(a ask, now time.Time) *pluginv1.DownloadProgress {
	d := a.Download
	if d == nil || d.Phase == "" {
		return nil
	}
	p := &pluginv1.DownloadProgress{Phase: phases[d.Phase], Downloads: int32(d.Downloads)} //nolint:gosec // a download count
	if p.Phase == "" {
		p.Phase = "downloading"
	}
	if d.Size > 0 && d.SizeLeft >= 0 && d.SizeLeft <= d.Size {
		p.BytesTotal, p.BytesLeft = d.Size, d.SizeLeft
	}
	if d.ETA > 0 {
		p.EstimatedCompletion = timestamppb.New(now.Add(time.Duration(d.ETA) * time.Second))
	}
	return p
}

// CheckStatus reads each target's ask. A target HolyArrs can't answer for
// now is left out, so it keeps its last status until the next pass.
func (r *router) CheckStatus(ctx context.Context, req *pluginv1.CheckStatusRequest) (*pluginv1.CheckStatusResponse, error) {
	conns := map[string]connection{}
	for _, c := range req.GetConnections() {
		conns[c.GetId()] = connectionFrom(c)
	}
	out := &pluginv1.CheckStatusResponse{}
	for _, t := range req.GetTargets() {
		conn, ok := conns[t.GetConnectionId()]
		if !ok {
			continue
		}
		if _, err := strconv.ParseInt(t.GetExternalId(), 10, 64); err != nil {
			continue
		}
		a, err := conn.holyarrs.getAsk(ctx, t.GetExternalId())
		var st *pluginv1.TargetStatus
		var ae *apiError
		switch {
		case errors.As(err, &ae) && ae.Status == http.StatusNotFound:
			st = &pluginv1.TargetStatus{Status: "failed", Message: "the ask was removed in HolyArrs"}
		case err != nil:
			continue
		default:
			st = statusOf(a, r.now())
		}
		st.Quality, st.ConnectionId = t.GetQuality(), conn.id
		out.Statuses = append(out.Statuses, st)
	}
	return out, nil
}

// ListConfigOptions fills the HD line select from HolyArrs' ask settings:
// the lines that are not extra copies (4K is one), for movies and shows.
func (r *router) ListConfigOptions(ctx context.Context, req *pluginv1.ListConfigOptionsRequest) (*pluginv1.ListConfigOptionsResponse, error) {
	conn := connectionFrom(req.GetConnection())
	lines, err := conn.holyarrs.askLines(ctx)
	if err != nil {
		return &pluginv1.ListConfigOptionsResponse{}, nil
	}
	seen := map[string]bool{}
	opts := []*pluginv1.ConfigOption{{Value: "", Label: "Person's default"}}
	kinds := make([]string, 0, len(lines))
	for k := range lines {
		kinds = append(kinds, k)
	}
	sort.Strings(kinds)
	for _, k := range kinds {
		for _, l := range lines[k] {
			if l.Extra || l.ID == "" || seen[l.ID] {
				continue
			}
			seen[l.ID] = true
			label := l.Name
			if label == "" {
				label = l.ID
			}
			opts = append(opts, &pluginv1.ConfigOption{Value: l.ID, Label: label})
		}
	}
	return &pluginv1.ListConfigOptionsResponse{OptionsByField: map[string]*pluginv1.ConfigOptionList{
		"quality": {Options: opts},
	}}, nil
}

// TestConnection checks the key reaches HolyArrs, and that Silo can be
// asked who requesters are.
func (r *router) TestConnection(ctx context.Context, req *pluginv1.TestConnectionRequest) (*pluginv1.TestConnectionResponse, error) {
	conn := connectionFrom(req.GetConnection())
	v, err := conn.holyarrs.health(ctx)
	if err != nil {
		return &pluginv1.TestConnectionResponse{Message: err.Error()}, nil
	}
	if _, err := conn.holyarrs.askLines(ctx); err != nil {
		return &pluginv1.TestConnectionResponse{Message: "the key can't read HolyArrs' ask settings (use an owner key): " + err.Error()}, nil
	}
	if s := r.silo.Load(); s == nil || s.key == "" || s.issuer == "" {
		return &pluginv1.TestConnectionResponse{Message: "HolyArrs " + v + " answers, but this plugin's Silo settings are not set"}, nil
	}
	return &pluginv1.TestConnectionResponse{Ok: true, Message: "HolyArrs " + v}, nil
}

func (r *router) Validate(_ context.Context, req *pluginv1.ValidateRequest) (*pluginv1.ValidateResponse, error) {
	switch connectionFrom(req.GetConnection()).unlinked {
	case unlinkedFail, unlinkedOwner:
		return &pluginv1.ValidateResponse{}, nil
	}
	return &pluginv1.ValidateResponse{FieldErrors: map[string]string{"unlinked": "choose fail or owner"}}, nil
}
