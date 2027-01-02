package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// world is the three apps, faked, over real files.
type world struct {
	t    *testing.T
	dir  string
	mu   sync.Mutex
	d    *daemon
	tors []map[string]any
	// files of each torrent, relative to save_path
	files     map[string][]string
	tags      map[string][]string // title id -> tags
	siloDown  bool
	playing   string
	protected int
	rescans   int
	unknown   bool // HolyArrs doesn't know the file
	busy      int  // this many requests are answered 429
	scans     []string
}

func TestMain(m *testing.M) {
	minVideoBytes = 1000
	os.Exit(m.Run())
}

func (w *world) p(rel string) string { return filepath.Join(w.dir, rel) }

func newWorld(t *testing.T) *world {
	for _, b := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(b); err != nil {
			t.Skip("needs " + b)
		}
	}
	w := &world{t: t, dir: t.TempDir(), files: map[string][]string{}, tags: map[string][]string{}}
	for _, d := range []string{"movies", "tv", "dl", "state", "originals"} {
		if err := os.Mkdir(w.p(d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write(t, w.p("state/key"), "k\n")
	srv := httptest.NewServer(w)
	t.Cleanup(srv.Close)
	cfg := &Config{StateDir: w.p("state"), MediaDir: w.dir, Libraries: []string{"movies", "tv"},
		OriginalsDir: "originals", WorkDir: ".recast", PollSeconds: 1, MinSavingPercent: 15,
		Profiles: map[Level]Profile{
			LevelNormal: {Preset: 10, CRF: 35, MinVMAF: 60},
			LevelSmall:  {Preset: 10, CRF: 50, MinVMAF: 30},
			Level720p:   {Preset: 10, CRF: 45, MinVMAF: 30, MaxHeight: 720},
		},
		Seeding:  Seeding{Public: public, Private: private},
		Holyarrs: Endpoint{srv.URL + "/holy", w.p("state/key")},
		Silo:     Endpoint{srv.URL + "/silo", w.p("state/key")},
	}
	cfg.Qbittorrent.URL, cfg.Qbittorrent.Category, cfg.Qbittorrent.KeepTag = srv.URL+"/qb", "holyarrs", "holyarrs-keep"
	if err := cfg.check(); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(w.p(".recast"), 0o755); err != nil {
		t.Fatal(err)
	}
	st, err := openStore(cfg.StateDir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.db.Close() })
	w.d = newDaemon(cfg, st)
	return w
}

// library is every video under the library and originals, as Silo lists it.
func (w *world) library() (out []string) {
	for _, d := range []string{"movies", "tv", "originals"} {
		filepath.WalkDir(w.p(d), func(p string, e os.DirEntry, err error) error {
			if err == nil && !e.IsDir() {
				out = append(out, p)
			}
			return nil
		})
	}
	return
}

func (w *world) ServeHTTP(rw http.ResponseWriter, r *http.Request) {
	w.mu.Lock()
	defer w.mu.Unlock()
	reply := func(v any) { json.NewEncoder(rw).Encode(v) }
	type m = map[string]any
	path := r.URL.Path
	if strings.HasPrefix(path, "/silo") && (w.siloDown || r.Header.Get("Authorization") != "Bearer k") {
		http.Error(rw, "down", 503)
		return
	}
	if strings.HasPrefix(path, "/holy") && r.Header.Get("X-Api-Key") != "k" {
		http.Error(rw, "no", 401)
		return
	}
	if w.busy > 0 {
		w.busy--
		rw.Header().Set("Retry-After", "1")
		http.Error(rw, "slow down", 429)
		return
	}
	switch {
	case path == "/qb/api/v2/torrents/info":
		reply(w.tors)
	case path == "/qb/api/v2/torrents/files":
		var fs []m
		for _, f := range w.files[r.URL.Query().Get("hash")] {
			fs = append(fs, m{"name": f})
		}
		reply(fs)
	case path == "/qb/api/v2/torrents/delete":
		h := r.FormValue("hashes")
		for _, f := range w.files[h] {
			os.Remove(w.p("dl/" + f))
		}
		w.tors = slices.DeleteFunc(w.tors, func(t map[string]any) bool { return t["hash"] == h })
	case path == "/holy/api/v1/downloads":
		var ds []m
		for i, t := range w.tors {
			ds = append(ds, m{"ID": i + 1, "ExternalID": strings.ToUpper(t["hash"].(string)), "State": "imported"})
		}
		reply(m{"downloads": ds})
	case path == "/holy/api/v1/imports":
		var is []m
		for i, t := range w.tors {
			state := "done"
			if t["importing"] == true {
				state = "placing"
			}
			is = append(is, m{"DownloadID": i + 1, "State": state})
		}
		reply(m{"imports": is})
	case path == "/holy/api/v1/titles":
		reply(m{"titles": []m{{"id": 1, "kind": "movie"}}})
	case path == "/holy/api/v1/titles/1/copies":
		var fs []m
		for i, p := range w.library() {
			if rel, _ := filepath.Rel(w.dir, p); !w.unknown {
				fs = append(fs, m{"ID": i + 1, "VersionID": 7, "RelativePath": rel})
			}
		}
		reply(m{"files": fs, "versions": []m{{"id": 7, "folder_path": w.dir}}})
	case strings.HasSuffix(path, "/choices"):
		w.protected++
	case strings.HasSuffix(path, "/rescan"):
		w.rescans++
	case path == "/silo/api/v2/profiles":
		reply(m{"items": []m{{"id": "p", "is_primary": true}}})
	case path == "/silo/api/v2/catalog/custom-tags":
		var ts []m
		for _, l := range w.tags {
			for _, t := range l {
				ts = append(ts, m{"tag": t})
			}
		}
		reply(m{"items": ts})
	case strings.HasPrefix(path, "/silo/api/v2/catalog/items/"):
		if r.Header.Get("X-Profile-Id") != "p" {
			http.Error(rw, "no profile", 400)
			return
		}
		t := w.tags[filepath.Base(path)]
		if t == nil {
			t = []string{}
		}
		reply(m{"custom_tags": t})
	case path == "/silo/api/v2/admin/catalog/items":
		items := []m{{"content_id": "show", "type": "series", "title": "Show"}}
		for _, p := range w.library() {
			// Title by file name: movies/a.mkv is title "a".
			id := strings.TrimSuffix(filepath.Base(p), filepath.Ext(p))
			it := m{"content_id": id, "type": "movie", "versions": []m{{"file_path": p}}}
			if strings.Contains(p, "/tv/") {
				it["type"], it["series_id"] = "episode", "show"
			}
			if ids := r.URL.Query()["content_ids"]; len(ids) == 0 || slices.Contains(ids, id) {
				items = append(items, it)
			}
		}
		reply(m{"items": items, "page": m{}})
	case path == "/silo/api/v2/admin/sessions":
		var ss []m
		if w.playing != "" {
			ss = append(ss, m{"media_item_id": w.playing})
		}
		reply(m{"items": ss})
	case path == "/silo/api/v2/scan":
		var b struct{ Path string }
		json.NewDecoder(r.Body).Decode(&b)
		w.scans = append(w.scans, b.Path)
		rw.WriteHeader(202)
	default:
		w.t.Errorf("unexpected request %s %s", r.Method, r.URL)
		http.NotFound(rw, r)
	}
}

var sample = struct {
	sync.Once
	raw []byte
}{}

// video makes a 12 s file with two audio tracks, a subtitle and chapters.
func (w *world) video(rel string, pad int) {
	w.t.Helper()
	sample.Do(func() {
		dir := w.t.TempDir()
		write(w.t, dir+"/s.srt", "1\n00:00:01,000 --> 00:00:03,000\nhello\n")
		write(w.t, dir+"/c.txt", ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=6000\ntitle=One\n")
		out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=1920x800:r=24:d=12",
			"-f", "lavfi", "-i", "sine=d=12", "-i", dir+"/s.srt", "-i", dir+"/c.txt", "-map", "0", "-map", "1", "-map", "1", "-map", "2",
			"-map_chapters", "3", "-c:v", "libx264", "-preset", "ultrafast", "-qp", "8", "-c:a", "aac", "-c:s", "srt", dir+"/v.mkv").CombinedOutput()
		if err != nil {
			w.t.Fatal(string(out))
		}
		sample.raw, _ = os.ReadFile(dir + "/v.mkv")
	})
	if len(sample.raw) == 0 {
		w.t.Fatal("no sample")
	}
	// Trailing zeros make it count as a real video without encoding minutes.
	write(w.t, w.p(rel), string(sample.raw))
	if err := os.Truncate(w.p(rel), int64(50<<20+pad)); err != nil {
		w.t.Fatal(err)
	}
}

func (w *world) torrent(hash, file, lib string, ratio, days float64) map[string]any {
	w.video("dl/"+file, len(w.tors))
	if lib != "" {
		if err := os.Link(w.p("dl/"+file), w.p(lib)); err != nil {
			w.t.Fatal(err)
		}
	}
	t := map[string]any{"hash": hash, "name": hash, "category": "holyarrs", "tags": "", "ratio": ratio,
		"seeding_time": int64(days * 86400), "progress": 1, "save_path": w.p("dl"), "content_path": w.p("dl/" + file), "private": false}
	w.tors = append(w.tors, t)
	w.files[hash] = []string{file}
	return t
}

func (w *world) look() Status {
	w.t.Helper()
	if err := w.d.look(context.Background()); err != nil {
		w.t.Fatal(err)
	}
	return w.d.snapshot()
}

func (w *world) encode(path string) {
	w.t.Helper()
	for _, j := range w.look().Queue {
		if j.Path == path {
			if err := w.d.encode(context.Background(), j); err != nil {
				w.t.Fatal(err)
			}
			return
		}
	}
	w.t.Fatalf("%s isn't queued: %+v", path, w.d.snapshot())
}

func exists(p string) bool { _, err := os.Lstat(p); return err == nil }

func TestEncodeSeedDelete(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	tor := w.torrent("aa", "a.mkv", "movies/a.mkv", 0.1, 1)
	seed, _ := statID(w.p("dl/a.mkv"))
	before := read(t, w.p("dl/a.mkv"))
	job := w.look().Queue[0]
	w.encode("movies/a.mkv")

	orig := w.p("originals/movies/a {edition-Original}.mkv")
	if o, err := statID(orig); err != nil || o.Inode != seed.Inode {
		t.Fatal("original not linked", err)
	}
	if read(t, w.p("dl/a.mkv")) != before {
		t.Fatal("the seeding file changed")
	}
	m, err := probe(context.Background(), w.p("movies/a.mkv"))
	if err != nil || m.Codec != "av1" || m.Level != LevelNormal || m.Width != 1920 || m.Height != 800 {
		t.Fatalf("%+v %v", m, err)
	}
	c, _ := count(context.Background(), w.p("movies/a.mkv"))
	if len(c.audio) != 2 || c.subs != 1 {
		t.Errorf("streams lost: %+v", c)
	}
	if w.protected != 0 || w.rescans != 1 {
		t.Errorf("protected %d, rescans %d", w.protected, w.rescans)
	}
	// The same job again, as queued by a round during the encode.
	if err := w.d.encode(context.Background(), job); err != nil || w.rescans != 1 {
		t.Errorf("encoded twice: %v", err)
	}

	// Required level not met: everything stays, and nothing is queued.
	if s := w.look(); len(s.Queue) != 0 || s.Torrents[0].Delete || !exists(orig) {
		t.Fatalf("%+v", s)
	}
	tor["ratio"] = 2.0
	w.look() // deletes the torrent
	w.look() // and then its second version
	if exists(w.p("dl/a.mkv")) || exists(orig) || exists(w.p("originals/movies/a {edition-Original}.mkv")) {
		t.Error("not cleaned up")
	}
	if !exists(w.p("movies/a.mkv")) || !exists(w.p("originals/movies")) {
		t.Error("removed too much")
	}
}

func TestNotDeleted(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.torrent("kept", "k.mkv", "", 9, 99)["tags"] = "x, holyarrs-keep"
	w.torrent("other", "o.mkv", "", 9, 99)["category"] = "mine"
	w.torrent("importing", "i.mkv", "", 9, 99)["importing"] = true
	w.torrent("half", "h.mkv", "", 9, 99)["progress"] = 0.5
	w.torrent("unknown", "u.mkv", "", 9, 99)["private"] = nil
	w.torrent("stuck", "s.mkv", "", 0.5, 99)
	w.torrent("cross1", "c1.mkv", "", 9, 99)
	w.torrent("cross2", "c2.mkv", "", 0, 0)
	os.Remove(w.p("dl/c2.mkv"))
	os.Link(w.p("dl/c1.mkv"), w.p("dl/c2.mkv"))
	w.torrent("missing", "m.mkv", "", 9, 99)
	os.Remove(w.p("dl/m.mkv"))
	w.look()
	if len(w.tors) != 9 {
		t.Errorf("deleted: %+v", w.d.snapshot().Torrents)
	}
}

func TestDryRun(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.d.cfg.DryRun = true
	w.torrent("aa", "a.mkv", "movies/a.mkv", 9, 99)
	s := w.look()
	if len(s.Queue) != 1 || !s.Torrents[0].Delete || len(w.tors) != 1 || !exists(w.p("dl/a.mkv")) {
		t.Errorf("%+v", s)
	}
}

func TestTags(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.video("movies/small.mkv", 0)
	w.video("movies/rare.mkv", 0)
	w.video("movies/kept.mkv", 0)
	w.video("tv/ep.mkv", 0)
	w.tags = map[string][]string{"small": {"shrink"}, "rare": {"rarely-watched"}, "kept": {"shrink", "keep"}, "show": {"shrink"}}
	got := map[string]Level{}
	for _, j := range w.look().Queue {
		got[j.Path] = j.Level
	}
	want := map[string]Level{"movies/small.mkv": LevelSmall, "movies/rare.mkv": LevelNormal, "tv/ep.mkv": LevelNormal}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("%v", got)
	}
	// Backfill is off, so only the shrink may start.
	if j, ok := w.d.next(); !ok || j.Path != "movies/small.mkv" {
		t.Errorf("%+v", j)
	}
	if j, ok := w.d.next(); ok {
		t.Errorf("backfill is off: %+v", j)
	}
	w.encode("movies/small.mkv")
	if w.protected != 1 {
		t.Error("a shrunk file must be protected from upgrades")
	}
	if exists(w.p("originals/movies/small {edition-Original}.mkv")) {
		t.Error("nothing seeds it, so no second version")
	}

	w.siloDown = true
	if err := w.d.look(context.Background()); err == nil {
		t.Error("Silo is down")
	}
}

func TestShrinkFromOriginal(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.torrent("aa", "a.mkv", "movies/a.mkv", 0, 0)
	w.encode("movies/a.mkv")
	w.tags["a"] = []string{"shrink"}
	j := w.look().Queue[0]
	orig := w.p("originals/movies/a {edition-Original}.mkv")
	if got := w.d.source(j); got != orig {
		t.Errorf("source %s", got)
	}
	// Another release under that name is not its original.
	os.Remove(orig)
	w.video("originals/movies/a {edition-Original}.mkv", 5)
	if got := w.d.source(j); got != w.p("movies/a.mkv") {
		t.Errorf("source %s", got)
	}
}

func TestDownscaleAndMP4(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.video("movies/x.mkv", 0)
	out, err := exec.Command("ffmpeg", "-v", "error", "-i", w.p("movies/x.mkv"), "-map", "0", "-c", "copy", "-c:s", "mov_text", w.p("movies/b.mp4")).CombinedOutput()
	if err != nil {
		t.Fatal(string(out))
	}
	os.Remove(w.p("movies/x.mkv"))
	m, err := probe(context.Background(), w.p("movies/b.mp4"))
	if err != nil {
		t.Fatal(err)
	}
	out2 := w.p(".recast/o.mp4")
	if err := run(context.Background(), "ffmpeg", encodeArgs(w.d.cfg.Profiles[Level720p], 45, m, Level720p, w.p("movies/b.mp4"), out2)...); err != nil {
		t.Fatal(err)
	}
	if v, err := verify(context.Background(), w.p("movies/b.mp4"), out2, m); err != nil || v <= 0 {
		t.Fatal(v, err)
	}
	if m, _ := probe(context.Background(), out2); m.Width != 1280 || m.Height != 534 || m.Level != Level720p {
		t.Errorf("%+v", m)
	}
}

func TestKeepsOriginalWhenPoor(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.video("movies/a.mkv", 0)
	p := w.d.cfg.Profiles[LevelNormal]
	p.MinVMAF = 101
	w.d.cfg.Profiles[LevelNormal] = p
	id, _ := statID(w.p("movies/a.mkv"))
	w.encode("movies/a.mkv")
	if now, _ := statID(w.p("movies/a.mkv")); !now.same(id) {
		t.Error("swapped anyway")
	}
	if s := w.look(); len(s.Queue) != 0 || s.Skipped["kept"] != 1 {
		t.Errorf("tried again: %+v", s)
	}
}

func TestWaitsWhilePlaying(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.video("movies/a.mkv", 0)
	j := w.look().Queue[0]
	id, _ := statID(w.p("movies/a.mkv"))
	w.playing = "a"
	write(t, w.p(".recast/encode.mkv"), "new")
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := w.d.place(ctx, j, w.p(".recast/encode.mkv"), 3, 99, 0); err == nil {
		t.Error("swapped while playing")
	}
	if now, _ := statID(w.p("movies/a.mkv")); !now.same(id) {
		t.Error("changed while playing")
	}
}

func TestUnknownToHolyarrs(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.video("movies/a.mkv", 0)
	w.unknown = true
	if err := w.d.encode(context.Background(), w.look().Queue[0]); err == nil {
		t.Error("encoded a file HolyArrs doesn't know")
	}
}

func TestRateLimited(t *testing.T) {
	t.Parallel()
	w := newWorld(t)
	w.busy = 2
	start := time.Now()
	if err := w.d.silo.scan(context.Background(), "/x"); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took < 2*time.Second || len(w.scans) != 1 || w.scans[0] != "/x" {
		t.Errorf("took %s, scans %q", took, w.scans)
	}
	w.busy = 5
	if err := w.d.silo.scan(context.Background(), "/x"); err == nil {
		t.Error("gave up quietly")
	}
}
