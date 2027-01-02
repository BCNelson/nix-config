package main

import (
	"errors"
	"fmt"
	"math"
	"net/url"
	"time"
)

// SeedRule is the two-level policy. An original goes only when the required
// level is met AND (the goal is met OR the timeout has passed).
type SeedRule struct {
	RequiredRatio float64 `json:"requiredRatio"`
	// RequiredDays of seeding also meet the required level; 0: only the
	// ratio does.
	RequiredDays float64 `json:"requiredDays"`
	GoalRatio    float64 `json:"goalRatio"`
	TimeoutDays  float64 `json:"timeoutDays"`
}

func (r SeedRule) check() error {
	// A zero rule would delete everything at once.
	if r.RequiredRatio <= 0 || r.GoalRatio < r.RequiredRatio || r.TimeoutDays <= 0 || r.RequiredDays < 0 {
		return fmt.Errorf("bad seed rule %+v: needs 0 < requiredRatio <= goalRatio and timeoutDays > 0", r)
	}
	return nil
}

// Torrent is the part of qBittorrent's torrent the rules read.
type Torrent struct {
	Hash        string  `json:"hash"`
	Name        string  `json:"name"`
	Category    string  `json:"category"`
	Tags        string  `json:"tags"`
	State       string  `json:"state"`
	Ratio       float64 `json:"ratio"`
	SeedingTime int64   `json:"seeding_time"` // seconds
	Progress    float64 `json:"progress"`
	Size        int64   `json:"size"`
	SavePath    string  `json:"save_path"`
	ContentPath string  `json:"content_path"`
	Tracker     string  `json:"tracker"`
	// Private is null until qBittorrent has the metadata.
	Private *bool `json:"private"`
}

type Verdict struct {
	Delete bool   `json:"delete"`
	Reason string `json:"reason"`
	// Stuck: past the timeout, but the required level isn't met.
	Stuck bool `json:"stuck"`
}

func (r SeedRule) decide(t Torrent) Verdict {
	days := (time.Duration(t.SeedingTime) * time.Second).Hours() / 24
	ratio := t.Ratio
	// qBittorrent says -1 when it cannot work one out. Never read as plenty.
	if ratio < 0 || math.IsNaN(ratio) {
		ratio = 0
	}
	required := ratio >= r.RequiredRatio || (r.RequiredDays > 0 && days >= r.RequiredDays)
	timedOut := days >= r.TimeoutDays
	at := fmt.Sprintf("ratio %.2f, %.1f days", ratio, days)
	switch {
	case !required && timedOut:
		return Verdict{Reason: at + ": required level not met, past the timeout", Stuck: true}
	case !required:
		return Verdict{Reason: at + ": required level not met"}
	case ratio >= r.GoalRatio:
		return Verdict{Delete: true, Reason: at + ": goal met"}
	case timedOut:
		return Verdict{Delete: true, Reason: at + ": required level met, goal timed out"}
	}
	return Verdict{Reason: at + ": required level met, seeding towards the goal"}
}

var errPrivacyUnknown = errors.New("not known yet whether it is private")

// ruleFor picks a tracker's own rule, else the public or private one.
func (s Seeding) ruleFor(t Torrent) (SeedRule, error) {
	if u, err := url.Parse(t.Tracker); err == nil {
		if r, ok := s.Trackers[u.Hostname()]; ok && u.Hostname() != "" {
			return r, nil
		}
	}
	switch {
	case t.Private == nil:
		return SeedRule{}, errPrivacyUnknown
	case *t.Private:
		return s.Private, nil
	}
	return s.Public, nil
}
