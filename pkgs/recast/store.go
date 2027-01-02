package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"path/filepath"
	"time"

	_ "modernc.org/sqlite"
)

// store remembers probes and outcomes. It is a cache of what is on disk plus
// a history: files carry their own level (levelTag), so losing it costs a
// rescan, not a second encode.
type store struct{ db *sql.DB }

// Record is what is known about one library file.
type Record struct {
	Path   string // relative to the media folder
	ID     FileID
	Media  Media
	State  string // "", failed, kept
	Detail string
	// Level a failed or kept outcome was for.
	Level Level
}

func openStore(dir string) (*store, error) {
	db, err := sql.Open("sqlite", "file:"+filepath.Join(dir, "recast.db")+"?_pragma=journal_mode(wal)&_pragma=busy_timeout(10000)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	_, err = db.Exec(`
		CREATE TABLE IF NOT EXISTS files (
			path TEXT PRIMARY KEY, inode INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL,
			media TEXT NOT NULL, state TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', level TEXT NOT NULL DEFAULT '');
		CREATE TABLE IF NOT EXISTS imported (hash TEXT PRIMARY KEY, seen_at INTEGER NOT NULL);
		CREATE TABLE IF NOT EXISTS encodes (
			id INTEGER PRIMARY KEY, path TEXT NOT NULL, level TEXT NOT NULL, before INTEGER NOT NULL, after INTEGER NOT NULL,
			vmaf REAL NOT NULL, inode INTEGER NOT NULL, source_inode INTEGER NOT NULL, seconds INTEGER NOT NULL, done_at INTEGER NOT NULL);`)
	return &store{db}, err
}

func (s *store) all() (map[string]Record, error) {
	rows, err := s.db.Query(`SELECT path, inode, size, mtime, media, state, detail, level FROM files`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]Record{}
	for rows.Next() {
		var r Record
		var inode int64
		var media string
		if err := rows.Scan(&r.Path, &inode, &r.ID.Size, &r.ID.MTime, &media, &r.State, &r.Detail, &r.Level); err != nil {
			return nil, err
		}
		r.ID.Inode = uint64(inode)
		if err := json.Unmarshal([]byte(media), &r.Media); err != nil {
			return nil, err
		}
		out[r.Path] = r
	}
	return out, rows.Err()
}

func (s *store) get(path string) (Record, bool, error) {
	all, err := s.all()
	r, ok := all[path]
	return r, ok, err
}

func (s *store) put(r Record) error {
	media, err := json.Marshal(r.Media)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(`INSERT OR REPLACE INTO files (path, inode, size, mtime, media, state, detail, level) VALUES (?,?,?,?,?,?,?,?)`,
		r.Path, int64(r.ID.Inode), r.ID.Size, r.ID.MTime, string(media), r.State, r.Detail, r.Level)
	return err
}

func (s *store) forget(path string) error {
	_, err := s.db.Exec(`DELETE FROM files WHERE path = ?`, path)
	return err
}

// markImported keeps what HolyArrs said: its lists only reach so far back.
func (s *store) markImported(hashes map[string]bool) error {
	for h := range hashes {
		if _, err := s.db.Exec(`INSERT OR IGNORE INTO imported (hash, seen_at) VALUES (?, ?)`, h, time.Now().Unix()); err != nil {
			return err
		}
	}
	return nil
}

func (s *store) wasImported(hash string) (bool, error) {
	var one int
	err := s.db.QueryRow(`SELECT 1 FROM imported WHERE hash = ?`, hash).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func (s *store) encoded(j Job, made FileID, vmaf float64, took time.Duration) error {
	_, err := s.db.Exec(`INSERT INTO encodes (path, level, before, after, vmaf, inode, source_inode, seconds, done_at) VALUES (?,?,?,?,?,?,?,?,?)`,
		j.Path, j.Level, j.Size, made.Size, vmaf, int64(made.Inode), int64(j.id.Inode), int64(took.Seconds()), time.Now().Unix())
	return err
}

// madeFrom says whether the file inode is our encode of source.
func (s *store) madeFrom(inode, source uint64) (bool, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM encodes WHERE inode = ? AND source_inode = ?`, int64(inode), int64(source)).Scan(&n)
	return n > 0, err
}

func (s *store) totals() (n int, before, after int64, err error) {
	err = s.db.QueryRow(`SELECT COUNT(*), COALESCE(SUM(before),0), COALESCE(SUM(after),0) FROM encodes`).Scan(&n, &before, &after)
	return
}
