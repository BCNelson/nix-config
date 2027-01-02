package main

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
)

// minVideoBytes leaves samples and trailers out.
var minVideoBytes int64 = 50 << 20

const (
	prioShrink = iota // asked for by hand
	prioNew
	prioBackfill
	prioStale // still pinned by a stale folder, so an encode only adds data
)

// Job is a file waiting to be encoded.
type Job struct {
	Path    string `json:"path"`
	Level   Level  `json:"level"`
	Prio    int    `json:"prio"`
	Size    int64  `json:"size"`
	id      FileID
	media   Media
	seeding bool
}

type TorrentView struct {
	Hash   string  `json:"hash"`
	Name   string  `json:"name"`
	Size   int64   `json:"size"`
	Ratio  float64 `json:"ratio"`
	Days   float64 `json:"days"`
	Delete bool    `json:"delete"`
	Stuck  bool    `json:"stuck"`
	Reason string  `json:"reason"`
}

// Status is what `recast status` shows.
type Status struct {
	DryRun     bool           `json:"dryRun"`
	At         time.Time      `json:"at"`
	LastError  string         `json:"lastError"`
	Encoding   string         `json:"encoding"`
	Queue      []Job          `json:"queue"`
	BackfillOn bool           `json:"backfillOn"`
	Skipped    map[string]int `json:"skipped"`
	Failed     []string       `json:"failed"`
	Review     []string       `json:"review"`
	Torrents   []TorrentView  `json:"torrents"`
	Encodes    int            `json:"encodes"`
	Before     int64          `json:"before"`
	After      int64          `json:"after"`
	FreeBytes  int64          `json:"freeBytes"`
}

type daemon struct {
	cfg   *Config
	store *store
	qbit  qbit
	holy  holyarrs
	silo  silo

	// files guards every change to names in the library and originals.
	files sync.Mutex

	mu     sync.Mutex
	status Status
	// later holds files whose encode couldn't be finished for a reason outside
	// the file, so one that keeps failing isn't encoded over and over.
	later map[string]time.Time
	wake  chan struct{}
}

func newDaemon(cfg *Config, st *store) *daemon {
	d := &daemon{
		cfg: cfg, store: st,
		qbit:  qbit{newAPI(cfg.Qbittorrent.URL, nil)},
		holy:  holyarrs{newAPI(cfg.Holyarrs.URL, keyHeader(cfg.Holyarrs.KeyFile, "X-Api-Key", ""))},
		silo:  silo{newAPI(cfg.Silo.URL, keyHeader(cfg.Silo.KeyFile, "Authorization", "Bearer "))},
		wake:  make(chan struct{}, 1),
		later: map[string]time.Time{},
	}
	// Silo allows a key 20 requests a second (HTTP 429 above), and every round
	// asks it about each title.
	d.silo.every = 100 * time.Millisecond
	return d
}

func (d *daemon) snapshot() Status {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.status
}

func (d *daemon) run(ctx context.Context) error {
	if !d.cfg.DryRun {
		// Half-finished encodes of an earlier run.
		if err := os.RemoveAll(d.cfg.path(d.cfg.WorkDir)); err != nil {
			return err
		}
		if err := os.MkdirAll(d.cfg.path(d.cfg.WorkDir), 0o775); err != nil {
			return err
		}
		go d.encodeLoop(ctx)
	}
	tick := time.NewTicker(time.Duration(d.cfg.PollSeconds) * time.Second)
	defer tick.Stop()
	for {
		err := d.look(ctx)
		if ctx.Err() != nil {
			return nil
		}
		if err != nil {
			slog.Error("this round failed", "error", err)
			d.mu.Lock()
			d.status.LastError = time.Now().Format(time.DateTime) + " " + err.Error()
			// Nothing may run on a picture that couldn't be renewed.
			d.status.Queue = nil
			d.mu.Unlock()
		}
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
}

// seedState is what qBittorrent holds, by inode.
type seedState struct {
	torrents []Torrent
	inodes   map[uint64][]string // inode -> hashes
	complete map[string]bool     // hashes whose files were all found
}

func (d *daemon) seedState(ctx context.Context) (*seedState, error) {
	ts, err := d.qbit.torrents(ctx)
	if err != nil {
		return nil, err
	}
	s := &seedState{torrents: ts, inodes: map[uint64][]string{}, complete: map[string]bool{}}
	for _, t := range ts {
		files, err := d.qbit.files(ctx, t)
		if err != nil {
			return nil, err
		}
		s.complete[t.Hash] = len(files) > 0
		for _, f := range files {
			id, err := statID(f)
			if errors.Is(err, fs.ErrNotExist) {
				s.complete[t.Hash] = false
				continue
			}
			if err != nil {
				return nil, err
			}
			s.inodes[id.Inode] = append(s.inodes[id.Inode], t.Hash)
		}
	}
	return s, nil
}

// look is one round: see what is there, decide, and delete what is done.
func (d *daemon) look(ctx context.Context) error {
	seeds, err := d.seedState(ctx)
	if err != nil {
		return err
	}
	done, err := d.holy.imported(ctx)
	if err != nil {
		return err
	}
	if err := d.store.markImported(done); err != nil {
		return err
	}
	catalog, err := d.silo.catalog(ctx)
	if err != nil {
		return err
	}
	queue, skipped, failed, err := d.plan(ctx, seeds, catalog)
	if err != nil {
		return err
	}
	views, err := d.seedPass(ctx, seeds)
	if err != nil {
		return err
	}
	review, err := d.originalsPass(ctx, seeds)
	if err != nil {
		return err
	}
	free, err := freeBytes(d.cfg.MediaDir)
	if err != nil {
		return err
	}
	n, before, after, err := d.store.totals()
	if err != nil {
		return err
	}
	d.mu.Lock()
	d.status = Status{DryRun: d.cfg.DryRun, At: time.Now(), LastError: d.status.LastError, Encoding: d.status.Encoding,
		Queue: queue, BackfillOn: d.cfg.Backfill.Enable, Skipped: skipped, Failed: failed, Review: review, Torrents: views,
		Encodes: n, Before: before, After: after, FreeBytes: free}
	d.mu.Unlock()
	select {
	case d.wake <- struct{}{}:
	default:
	}
	return nil
}

// plan walks the library and works out what is left to encode.
func (d *daemon) plan(ctx context.Context, seeds *seedState, catalog map[string]*siloTitle) (queue []Job, skipped map[string]int, failed []string, err error) {
	known, err := d.store.all()
	if err != nil {
		return nil, nil, nil, err
	}
	stale, err := d.staleInodes()
	if err != nil {
		return nil, nil, nil, err
	}
	skipped = map[string]int{}
	seen := map[string]bool{}
	settle := time.Duration(d.cfg.SettleMinutes) * time.Minute
	for _, lib := range d.cfg.Libraries {
		root := d.cfg.path(lib)
		err := filepath.WalkDir(root, func(p string, e fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if strings.HasPrefix(e.Name(), ".") && p != root {
				if e.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if !e.Type().IsRegular() || !isVideo(e.Name()) {
				return nil
			}
			fi, err := e.Info()
			if err != nil {
				if errors.Is(err, fs.ErrNotExist) {
					return nil
				}
				return err
			}
			if fi.Size() < minVideoBytes {
				return nil
			}
			rel, err := filepath.Rel(d.cfg.MediaDir, p)
			if err != nil {
				return err
			}
			seen[rel] = true
			id := idOf(fi)
			r, ok := known[rel]
			if !ok || !r.ID.same(id) {
				if fileAge(fi, time.Now()) < settle {
					skipped["just arrived"]++
					return nil
				}
				m, err := probe(ctx, p)
				if ctx.Err() != nil {
					return ctx.Err()
				}
				r = Record{Path: rel, ID: id, Media: m}
				if err != nil {
					r.State, r.Detail, r.Level = "failed", err.Error(), Level720p
				}
				if err := d.store.put(r); err != nil {
					return err
				}
			}
			hashes := seeds.inodes[id.Inode]
			title := catalog[p]
			if title == nil {
				// Not scanned yet, so its tags aren't known either.
				skipped["not in Silo yet"]++
				return nil
			}
			level, ok := wanted(title.Kind, title.Tags, LevelOriginal)
			if !ok {
				skipped["tagged keep"]++
				return nil
			}
			if why := skipReason(d.cfg.Skip, rel, r.Media, level); why != "" && r.Media.Codec != "" {
				skipped[generalReason(why)]++
				return nil
			}
			if r.State != "" && levelRank[r.Level] >= levelRank[level] {
				if r.State == "failed" {
					failed = append(failed, rel+": "+r.Detail)
				} else {
					skipped[r.State]++
				}
				return nil
			}
			for _, h := range hashes {
				if ok, err := d.store.wasImported(strings.ToLower(h)); err != nil {
					return err
				} else if !ok {
					skipped["import not done"]++
					return nil
				}
			}
			j := Job{Path: rel, Level: level, Size: id.Size, id: id, media: r.Media, seeding: len(hashes) > 0}
			switch {
			case level != LevelNormal:
				j.Prio = prioShrink
			case j.seeding:
				j.Prio = prioNew
			case stale[id.Inode]:
				j.Prio = prioStale
			default:
				j.Prio = prioBackfill
			}
			queue = append(queue, j)
			return nil
		})
		if err != nil {
			return nil, nil, nil, err
		}
	}
	for rel := range known {
		if !seen[rel] {
			if err := d.store.forget(rel); err != nil {
				return nil, nil, nil, err
			}
		}
	}
	slices.SortFunc(queue, func(a, b Job) int {
		return cmp.Or(cmp.Compare(a.Prio, b.Prio), cmp.Compare(b.Size, a.Size), cmp.Compare(a.Path, b.Path))
	})
	return queue, skipped, failed, nil
}

// generalReason drops a skip reason's numbers, to count by.
func generalReason(s string) string {
	s, _, _ = strings.Cut(s, " (")
	return s
}

func (d *daemon) staleInodes() (map[uint64]bool, error) {
	out := map[uint64]bool{}
	for _, dir := range d.cfg.StaleDirs {
		err := filepath.WalkDir(d.cfg.path(dir), func(p string, e fs.DirEntry, err error) error {
			if errors.Is(err, fs.ErrNotExist) || errors.Is(err, fs.ErrPermission) {
				return nil
			}
			if err != nil {
				return err
			}
			if e.Type().IsRegular() && isVideo(e.Name()) {
				if id, err := statID(p); err == nil && id.Links > 1 {
					out[id.Inode] = true
				}
			}
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	return out, nil
}

// judge is the whole decision about one torrent.
func (d *daemon) judge(t Torrent, seeds *seedState) (Verdict, error) {
	if d.cfg.Qbittorrent.KeepTag != "" {
		for _, tag := range strings.Split(t.Tags, ",") {
			if strings.TrimSpace(tag) == d.cfg.Qbittorrent.KeepTag {
				return Verdict{Reason: "tagged " + d.cfg.Qbittorrent.KeepTag}, nil
			}
		}
	}
	if t.Progress < 1 {
		return Verdict{Reason: "still downloading"}, nil
	}
	rule, err := d.cfg.Seeding.ruleFor(t)
	if err != nil {
		return Verdict{Reason: err.Error()}, nil
	}
	v := rule.decide(t)
	if !v.Delete {
		return v, nil
	}
	imported, err := d.store.wasImported(strings.ToLower(t.Hash))
	if err != nil {
		return Verdict{}, err
	}
	if !imported {
		return Verdict{Reason: v.Reason + ", but HolyArrs hasn't finished importing it"}, nil
	}
	if !seeds.complete[t.Hash] {
		return Verdict{Reason: v.Reason + ", but some of its files are missing"}, nil
	}
	for _, hashes := range seeds.inodes {
		if slices.Contains(hashes, t.Hash) {
			for _, h := range hashes {
				if h != t.Hash {
					return Verdict{Reason: v.Reason + ", but another torrent shares its files"}, nil
				}
			}
		}
	}
	for _, o := range seeds.torrents {
		if o.Hash != t.Hash && o.ContentPath != "" && o.ContentPath == t.ContentPath {
			return Verdict{Reason: v.Reason + ", but another torrent shares its folder"}, nil
		}
	}
	return v, nil
}

func (d *daemon) seedPass(ctx context.Context, seeds *seedState) ([]TorrentView, error) {
	var out []TorrentView
	for _, t := range seeds.torrents {
		if t.Category != d.cfg.Qbittorrent.Category {
			continue
		}
		v, err := d.judge(t, seeds)
		if err != nil {
			return nil, err
		}
		out = append(out, TorrentView{t.Hash, t.Name, t.Size, t.Ratio, float64(t.SeedingTime) / 86400, v.Delete, v.Stuck, v.Reason})
		if !v.Delete || d.cfg.DryRun {
			continue
		}
		if d.snapshot().Encoding != "" && d.isSource(t.Hash, seeds) {
			continue // its data is being read; next round
		}
		slog.Info("seeding over, deleting the torrent and its data", "torrent", t.Name, "why", v.Reason)
		if err := d.qbit.delete(ctx, t.Hash); err != nil {
			return nil, err
		}
	}
	return out, nil
}

func (d *daemon) isSource(hash string, seeds *seedState) bool {
	id, err := statID(d.cfg.path(d.snapshot().Encoding))
	return err != nil || slices.Contains(seeds.inodes[id.Inode], hash)
}

// originalsPass removes the links whose seeding is over.
func (d *daemon) originalsPass(ctx context.Context, seeds *seedState) (review []string, err error) {
	d.files.Lock()
	defer d.files.Unlock()
	root := d.cfg.path(d.cfg.OriginalsDir)
	busy := ""
	if e := d.snapshot().Encoding; e != "" {
		busy, _ = originalPath(root, e)
	}
	gone := map[string]bool{}
	err = filepath.WalkDir(root, func(p string, e fs.DirEntry, err error) error {
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if !e.Type().IsRegular() || p == busy {
			return nil // busy: it may be what is being encoded from
		}
		orig, err := statID(p)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		ext := filepath.Ext(rel)
		lib := d.cfg.path(strings.TrimSuffix(strings.TrimSuffix(rel, ext), " {edition-Original}") + ext)
		var have *FileID
		if id, err := statID(lib); err == nil {
			have = &id
		} else if !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		switch judgeOriginal(orig, have, len(seeds.inodes[orig.Inode]) > 0) {
		case originalReport:
			review = append(review, filepath.Join(d.cfg.OriginalsDir, rel))
		case originalRemove:
			if d.cfg.DryRun {
				return nil
			}
			slog.Info("removing the original's second version", "file", rel)
			if err := os.Remove(p); err != nil {
				return err
			}
			gone[filepath.Dir(p)] = true
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for dir := range gone {
		if err := d.silo.scan(ctx, dir); err != nil {
			slog.Warn("Silo scan", "error", err)
		}
		// Empty folders go, up to the library's own.
		for p := dir; filepath.Dir(p) != root && p != root && os.Remove(p) == nil; p = filepath.Dir(p) {
		}
	}
	return review, nil
}

func (d *daemon) setEncoding(path string) {
	d.mu.Lock()
	d.status.Encoding = path
	d.mu.Unlock()
}

// next is the first job that may run now.
func (d *daemon) next() (Job, bool) {
	free, err := freeBytes(d.cfg.MediaDir)
	if err != nil {
		return Job{}, false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	for i, j := range d.status.Queue {
		if time.Now().Before(d.later[j.Path]) {
			continue
		}
		if free-j.Size < d.cfg.MinFreeBytes {
			continue
		}
		if j.Prio >= prioBackfill && (!d.cfg.Backfill.Enable || free < d.cfg.Backfill.MinFreeBytes) {
			continue
		}
		// A copy: snapshot() hands the slice out.
		d.status.Queue = slices.Delete(slices.Clone(d.status.Queue), i, i+1)
		return j, true
	}
	return Job{}, false
}

func (d *daemon) encodeLoop(ctx context.Context) {
	for {
		j, ok := d.next()
		if !ok {
			select {
			case <-ctx.Done():
				return
			case <-d.wake:
				continue
			}
		}
		d.setEncoding(j.Path)
		err := d.encode(ctx, j)
		d.setEncoding("")
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			slog.Error("encode", "file", j.Path, "error", err)
			d.mu.Lock()
			d.later[j.Path] = time.Now().Add(24 * time.Hour)
			d.mu.Unlock()
		}
	}
}

// outcome remembers that a file stays as it is, so it isn't tried each round.
func (d *daemon) outcome(j Job, state, detail string) error {
	slog.Info("original stays", "file", j.Path, "state", state, "why", detail)
	return d.store.put(Record{Path: j.Path, ID: j.id, Media: j.media, State: state, Detail: detail, Level: j.Level})
}

func (d *daemon) encode(ctx context.Context, j Job) error {
	p, ok := d.cfg.Profiles[j.Level]
	if !ok {
		return d.outcome(j, "failed", "no profile "+string(j.Level))
	}
	lib := d.cfg.path(j.Path)
	// A round that ran during the last encode queued that file again.
	if now, err := statID(lib); err != nil || !now.same(j.id) {
		return err
	}
	if r, ok, err := d.store.get(j.Path); err != nil {
		return err
	} else if ok && r.ID.same(j.id) && r.State != "" && levelRank[r.Level] >= levelRank[j.Level] {
		return nil
	}
	// Asked before the hours of work, not after.
	if _, err := d.holy.find(ctx, lib); err != nil {
		return err
	}
	out := d.cfg.path(d.cfg.WorkDir, "encode"+strings.ToLower(filepath.Ext(j.Path)))
	defer os.Remove(out)
	src := d.source(j)
	started := time.Now()
	var vmaf float64
	crfs := []int{p.CRF}
	if p.RetryCRF > 0 {
		crfs = append(crfs, p.RetryCRF)
	}
	for i, crf := range crfs {
		slog.Info("encoding", "file", j.Path, "level", j.Level, "crf", crf)
		if err := run(ctx, "ffmpeg", encodeArgs(p, crf, j.media, j.Level, src, out)...); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return d.outcome(j, "failed", err.Error())
		}
		var err error
		if vmaf, err = verify(ctx, src, out, j.media); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return d.outcome(j, "failed", err.Error())
		}
		if vmaf >= p.MinVMAF {
			break
		}
		if i == len(crfs)-1 {
			return d.outcome(j, "kept", fmt.Sprintf("VMAF %.1f is under %.1f", vmaf, p.MinVMAF))
		}
	}
	fi, err := os.Stat(out)
	if err != nil {
		return err
	}
	if saved := 100 * (1 - float64(fi.Size())/float64(j.Size)); saved < d.cfg.MinSavingPercent {
		return d.outcome(j, "kept", fmt.Sprintf("would save only %.0f%%", saved))
	}
	return d.place(ctx, j, out, fi.Size(), vmaf, time.Since(started))
}

// source prefers the original, while it is still there, over our encode of it.
// Only that very original: after an upgrade the same name may still hold an
// older release that is being seeded.
func (d *daemon) source(j Job) string {
	lib := d.cfg.path(j.Path)
	o, err := originalPath(d.cfg.path(d.cfg.OriginalsDir), j.Path)
	if err != nil {
		return lib
	}
	id, err := statID(o)
	if err != nil {
		return lib
	}
	if made, err := d.store.madeFrom(j.id.Inode, id.Inode); err != nil || !made {
		return lib
	}
	return o
}

// place swaps the encode in once nobody is watching, and tells the apps.
func (d *daemon) place(ctx context.Context, j Job, out string, size int64, vmaf float64, took time.Duration) error {
	lib := d.cfg.path(j.Path)
	for {
		catalog, err := d.silo.catalog(ctx)
		if err == nil {
			title := catalog[lib]
			if title == nil {
				return fmt.Errorf("Silo no longer has it")
			}
			if level, ok := wanted(title.Kind, title.Tags, LevelOriginal); !ok || levelRank[level] < levelRank[j.Level] {
				slog.Info("its tags changed, dropping the encode", "file", j.Path)
				return nil
			}
			var playing map[string]bool
			if playing, err = d.silo.playing(ctx); err == nil && !playing[lib] {
				break
			}
		}
		// Busy, or Silo can't say: hold on to the encode.
		slog.Info("waiting to swap", "file", j.Path, "error", err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(2 * time.Minute):
		}
	}
	known, err := d.holy.find(ctx, lib)
	if err != nil {
		return err
	}
	if j.Level != LevelNormal {
		if err := d.holy.protect(ctx, known); err != nil {
			return err
		}
	}
	original := ""
	if j.seeding {
		if original, err = originalPath(d.cfg.path(d.cfg.OriginalsDir), j.Path); err != nil {
			slog.Warn("no second version for this one", "error", err)
			original = ""
		}
	}
	made, err := statID(out)
	if err != nil {
		return err
	}
	d.files.Lock()
	err = swap(lib, j.id, out, original)
	d.files.Unlock()
	if err != nil {
		return err
	}
	slog.Info("swapped", "file", j.Path, "level", j.Level, "before", j.Size, "after", size, "vmaf", vmaf, "took", took.Round(time.Second))
	// The swap is done whatever happens below; both apps also find out on
	// their own later.
	if err := d.store.encoded(j, made, vmaf, took); err != nil {
		slog.Warn("history", "error", err)
	}
	if err := d.holy.rescan(ctx, known); err != nil {
		slog.Warn("HolyArrs rescan", "error", err)
	}
	for _, p := range []string{lib, original} {
		if p == "" {
			continue
		}
		if err := d.silo.scan(ctx, p); err != nil {
			slog.Warn("Silo scan", "error", err)
		}
	}
	return nil
}
