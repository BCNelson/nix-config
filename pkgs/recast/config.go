package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

// Config is written by the NixOS module (modules/nixos/recast.nix), which
// documents and defaults every field.
type Config struct {
	// DryRun only looks and logs: no encode, no swap, no delete.
	DryRun   bool   `json:"dryRun"`
	StateDir string `json:"stateDir"`
	Listen   string `json:"listen"`

	// MediaDir holds everything below. All of it must be one filesystem:
	// originals are hardlinks and encodes are renamed into place.
	MediaDir     string   `json:"mediaDir"`
	Libraries    []string `json:"libraries"`    // relative to MediaDir: movies, tv
	OriginalsDir string   `json:"originalsDir"` // relative to MediaDir
	WorkDir      string   `json:"workDir"`      // relative to MediaDir, hidden
	// StaleDirs hold files nothing seeds any more but that still pin library
	// files through hardlinks. Never touched; files linked there go last.
	StaleDirs []string `json:"staleDirs"`

	PollSeconds   int `json:"pollSeconds"`
	SettleMinutes int `json:"settleMinutes"`

	Profiles map[Level]Profile `json:"profiles"`
	Skip     Skip              `json:"skip"`
	Seeding  Seeding           `json:"seeding"`
	Backfill Backfill          `json:"backfill"`

	// MinSavingPercent: an encode that saves less is thrown away.
	MinSavingPercent float64 `json:"minSavingPercent"`
	MinFreeBytes     int64   `json:"minFreeBytes"`

	Qbittorrent struct {
		URL      string `json:"url"`
		Category string `json:"category"`
		KeepTag  string `json:"keepTag"`
	} `json:"qbittorrent"`
	Holyarrs Endpoint `json:"holyarrs"`
	Silo     Endpoint `json:"silo"`
}

type Endpoint struct {
	URL     string `json:"url"`
	KeyFile string `json:"keyFile"`
}

// Level is how far a file has been taken. Each is at most one step per file.
type Level string

const (
	LevelOriginal Level = ""
	LevelNormal   Level = "normal"
	LevelSmall    Level = "small"
	Level720p     Level = "small-720p"
)

var levelRank = map[Level]int{LevelOriginal: 0, LevelNormal: 1, LevelSmall: 2, Level720p: 3}

// Profile is how one level encodes (SVT-AV1, 10-bit).
type Profile struct {
	Preset int `json:"preset"`
	CRF    int `json:"crf"`
	// RetryCRF is tried once when MinVMAF is missed; 0 doesn't retry.
	RetryCRF  int     `json:"retryCrf"`
	MaxHeight int     `json:"maxHeight"`
	MinVMAF   float64 `json:"minVmaf"`
}

type Skip struct {
	HDR       bool `json:"hdr"`
	MaxHeight int  `json:"maxHeight"`
	// EfficientKbps: HEVC at or under this, by class (2160, 1080, 720, 480),
	// is left alone.
	EfficientKbps map[string]int `json:"efficientKbps"`
}

type Seeding struct {
	Public   SeedRule            `json:"public"`
	Private  SeedRule            `json:"private"`
	Trackers map[string]SeedRule `json:"trackers"`
}

type Backfill struct {
	Enable       bool  `json:"enable"`
	MinFreeBytes int64 `json:"minFreeBytes"`
}

func loadConfig(path string) (*Config, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c Config
	if err := json.Unmarshal(raw, &c); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &c, c.check()
}

func (c *Config) check() error {
	var errs []error
	if !filepath.IsAbs(c.MediaDir) {
		errs = append(errs, errors.New("mediaDir must be absolute"))
	}
	if len(c.Libraries) == 0 {
		errs = append(errs, errors.New("no libraries"))
	}
	for _, d := range append([]string{c.OriginalsDir, c.WorkDir}, c.Libraries...) {
		if d == "" || !filepath.IsLocal(d) {
			errs = append(errs, fmt.Errorf("%q must be a path inside mediaDir", d))
		}
	}
	if c.PollSeconds <= 0 {
		errs = append(errs, errors.New("pollSeconds must be positive"))
	}
	if _, ok := c.Profiles[LevelNormal]; !ok {
		errs = append(errs, errors.New("no normal profile"))
	}
	for _, r := range append([]SeedRule{c.Seeding.Public, c.Seeding.Private}, mapValues(c.Seeding.Trackers)...) {
		errs = append(errs, r.check())
	}
	return errors.Join(errs...)
}

func mapValues[K comparable, V any](m map[K]V) []V {
	out := make([]V, 0, len(m))
	for _, v := range m {
		out = append(out, v)
	}
	return out
}

func (c *Config) path(rel ...string) string {
	return filepath.Join(append([]string{c.MediaDir}, rel...)...)
}
