package main

import (
	"errors"
	"math"
	"os"
	"path/filepath"
	"testing"
)

var (
	public  = SeedRule{RequiredRatio: 1, GoalRatio: 2, TimeoutDays: 30}
	private = SeedRule{RequiredRatio: 1, RequiredDays: 30, GoalRatio: 2, TimeoutDays: 90}
)

func TestSeedRule(t *testing.T) {
	for _, c := range []struct {
		name          string
		r             SeedRule
		ratio, days   float64
		delete, stuck bool
	}{
		{"new", public, 0, 0, false, false},
		{"public below required", public, 0.99, 29, false, false},
		{"public below required, past timeout", public, 0.99, 1000, false, true},
		{"public required met, goal not", public, 1.5, 29, false, false},
		{"public timeout at required", public, 1, 30, true, false},
		{"public goal", public, 2, 0, true, false},
		{"private days stand in for the ratio, not the goal", private, 0, 31, false, false},
		{"private goal without days", private, 2, 1, true, false},
		{"private timeout by days alone", private, 0, 90, true, false},
		{"private nothing met", private, 0.5, 29, false, false},
		{"unknown ratio", public, -1, 10, false, false},
		{"NaN ratio", public, math.NaN(), 40, false, true},
	} {
		v := c.r.decide(Torrent{Ratio: c.ratio, SeedingTime: int64(c.days * 86400)})
		if v.Delete != c.delete || v.Stuck != c.stuck {
			t.Errorf("%s: %+v", c.name, v)
		}
	}
	for _, r := range []SeedRule{{}, {RequiredRatio: 2, GoalRatio: 1, TimeoutDays: 1}, {RequiredRatio: 1, GoalRatio: 1}} {
		if r.check() == nil {
			t.Errorf("%+v accepted", r)
		}
	}
}

func TestRuleFor(t *testing.T) {
	yes, no := true, false
	own := SeedRule{RequiredRatio: 5, GoalRatio: 5, TimeoutDays: 5}
	s := Seeding{Public: public, Private: private, Trackers: map[string]SeedRule{"t.example": own}}
	if r, _ := s.ruleFor(Torrent{Private: &yes}); r != private {
		t.Error("private")
	}
	if r, _ := s.ruleFor(Torrent{Private: &no, Tracker: "udp://other.example:1/announce"}); r != public {
		t.Error("public")
	}
	if r, _ := s.ruleFor(Torrent{Private: &no, Tracker: "https://t.example:443/x/announce"}); r != own {
		t.Error("tracker's own")
	}
	if _, err := s.ruleFor(Torrent{}); !errors.Is(err, errPrivacyUnknown) {
		t.Error("unknown privacy must not pick a rule")
	}
}

func TestSkip(t *testing.T) {
	s := Skip{EfficientKbps: map[string]int{"1080": 3500}}
	ok := Media{Codec: "h264", Width: 1920, Height: 800, Kbps: 8000, Duration: 60}
	with := func(f func(*Media)) Media { m := ok; f(&m); return m }
	for _, c := range []struct {
		name, file string
		m          Media
		level      Level
		skip       bool
	}{
		{"h264", "a.mkv", ok, LevelNormal, false},
		{"avi", "a.avi", ok, LevelNormal, true},
		{"upper case", "a.MKV", ok, LevelNormal, false},
		{"av1", "a.mkv", with(func(m *Media) { m.Codec = "av1" }), LevelNormal, true},
		{"av1 shrink", "a.mkv", with(func(m *Media) { m.Codec = "av1" }), LevelSmall, false},
		{"small hevc", "a.mkv", with(func(m *Media) { m.Codec, m.Kbps = "hevc", 3000 }), LevelNormal, true},
		{"small hevc shrink", "a.mkv", with(func(m *Media) { m.Codec, m.Kbps = "hevc", 3000 }), LevelSmall, false},
		{"large hevc", "a.mkv", with(func(m *Media) { m.Codec = "hevc" }), LevelNormal, false},
		{"dolby vision", "a.mkv", with(func(m *Media) { m.DV = true }), LevelSmall, true},
		{"interlaced", "a.mkv", with(func(m *Media) { m.Interlaced = true }), LevelNormal, true},
		{"our normal", "a.mkv", with(func(m *Media) { m.Level = LevelNormal }), LevelNormal, true},
		{"our normal shrinks", "a.mkv", with(func(m *Media) { m.Level = LevelNormal }), LevelSmall, false},
		{"shrunk once", "a.mkv", with(func(m *Media) { m.Level = LevelSmall }), LevelSmall, true},
	} {
		if why := skipReason(s, c.file, c.m, c.level); (why != "") != c.skip {
			t.Errorf("%s: %q", c.name, why)
		}
	}
}

func TestWanted(t *testing.T) {
	for _, c := range []struct {
		kind   string
		tags   []string
		season Level
		level  Level
		ok     bool
	}{
		{"movie", nil, "", LevelNormal, true},
		{"movie", []string{"shrink"}, "", LevelSmall, true},
		{"movie", []string{"rarely-watched"}, "", LevelNormal, true},
		{"series", []string{"shrink"}, "", LevelNormal, true},
		{"series", []string{"rarely-watched"}, "", LevelNormal, true},
		{"series", []string{"shrink"}, Level720p, Level720p, true},
		{"movie", []string{"shrink", "keep"}, "", "", false},
		{"series", []string{"keep"}, Level720p, "", false},
	} {
		if l, ok := wanted(c.kind, c.tags, c.season); l != c.level || ok != c.ok {
			t.Errorf("%+v: %q %v", c, l, ok)
		}
	}
}

func write(t *testing.T, p, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, p string) string {
	t.Helper()
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestSwap(t *testing.T) {
	setup := func(t *testing.T) (seed, lib, enc, orig string, id FileID) {
		dir := t.TempDir()
		seed, lib, enc = dir+"/seed/f.mkv", dir+"/tv/f.mkv", dir+"/work/e.mkv"
		orig, err := originalPath(dir+"/originals", "tv/f.mkv")
		if err != nil {
			t.Fatal(err)
		}
		write(t, seed, "original")
		write(t, enc, "new")
		os.MkdirAll(dir+"/tv", 0o755)
		if err := os.Link(seed, lib); err != nil {
			t.Fatal(err)
		}
		id, err = statID(lib)
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	check := func(t *testing.T, seed, lib, orig string) {
		if read(t, seed) != "original" || read(t, lib) != "new" || read(t, orig) != "original" {
			t.Error("wrong contents after the swap")
		}
	}
	t.Run("plain", func(t *testing.T) {
		seed, lib, enc, orig, id := setup(t)
		if err := swap(lib, id, enc, orig); err != nil {
			t.Fatal(err)
		}
		check(t, seed, lib, orig)
	})
	t.Run("interrupted after the link", func(t *testing.T) {
		seed, lib, enc, orig, id := setup(t)
		if err := linkOriginal(lib, id, orig); err != nil {
			t.Fatal(err)
		}
		if read(t, lib) != "original" {
			t.Error("library touched early")
		}
		o, _ := statID(orig)
		if judgeOriginal(o, &id, true) != originalRemove {
			t.Error("a link of an unswapped file should be cleaned up")
		}
		if err := swap(lib, id, enc, orig); err != nil {
			t.Fatal(err)
		}
		check(t, seed, lib, orig)
	})
	t.Run("library file replaced meanwhile", func(t *testing.T) {
		_, lib, enc, orig, id := setup(t)
		os.Remove(lib)
		write(t, lib, "upgrade")
		if err := swap(lib, id, enc, orig); !errors.Is(err, errChanged) {
			t.Fatal(err)
		}
		if read(t, lib) != "upgrade" {
			t.Error("upgrade lost")
		}
	})
	t.Run("another release's last copy", func(t *testing.T) {
		_, lib, enc, orig, id := setup(t)
		write(t, orig, "older")
		if err := swap(lib, id, enc, orig); err == nil {
			t.Fatal("overwrote the last copy")
		}
		if read(t, orig) != "older" || read(t, lib) != "original" {
			t.Error("something changed")
		}
	})
	t.Run("another release, still seeded", func(t *testing.T) {
		seed, lib, enc, orig, id := setup(t)
		write(t, seed+".old", "older")
		os.MkdirAll(filepath.Dir(orig), 0o755)
		os.Link(seed+".old", orig)
		if err := swap(lib, id, enc, orig); err != nil {
			t.Fatal(err)
		}
		check(t, seed, lib, orig)
	})
}

func TestJudgeOriginal(t *testing.T) {
	one, two := FileID{Inode: 1, Size: 9, Links: 1}, FileID{Inode: 1, Size: 9, Links: 2}
	lib, empty := &FileID{Inode: 2, Size: 5, Links: 1}, &FileID{Inode: 2, Links: 1}
	for _, c := range []struct {
		name    string
		orig    FileID
		lib     *FileID
		seeding bool
		want    originalVerdict
	}{
		{"seeding", two, lib, true, originalKeep},
		{"seeding, title gone", two, nil, true, originalKeep},
		{"over", one, lib, false, originalRemove},
		{"over, but the only copy", one, nil, false, originalReport},
		{"over, library file empty", one, empty, false, originalReport},
		{"over, linked elsewhere", two, lib, false, originalReport},
	} {
		if got := judgeOriginal(c.orig, c.lib, c.seeding); got != c.want {
			t.Errorf("%s: %v", c.name, got)
		}
	}
}
