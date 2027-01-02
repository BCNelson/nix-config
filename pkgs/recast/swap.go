package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// FileID tells whether a path still holds the file we looked at.
type FileID struct {
	Inode uint64
	Size  int64
	MTime int64
	Links uint64
}

func idOf(fi os.FileInfo) FileID {
	st := fi.Sys().(*syscall.Stat_t)
	return FileID{Inode: st.Ino, Size: fi.Size(), MTime: fi.ModTime().UnixNano(), Links: uint64(st.Nlink)}
}

func statID(path string) (FileID, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return FileID{}, err
	}
	if !fi.Mode().IsRegular() {
		return FileID{}, fmt.Errorf("%s: not a regular file", path)
	}
	return idOf(fi), nil
}

func (a FileID) same(b FileID) bool {
	return a.Inode == b.Inode && a.Size == b.Size && a.MTime == b.MTime
}

var errChanged = errors.New("the library file changed while it was being encoded")

// originalPath is where the original of a library file shows up as a second
// version in Silo. The edition tag is what makes the encode the default:
// Silo puts untagged files first, and otherwise prefers the larger file.
func originalPath(originals, rel string) (string, error) {
	ext := filepath.Ext(rel)
	p := filepath.Join(originals, rel[:len(rel)-len(ext)]+" {edition-Original}"+ext)
	if len(filepath.Base(p)) > 255 {
		return "", fmt.Errorf("name too long for an original link: %s", rel)
	}
	return p, nil
}

// swap puts encoded in lib's place. The library file is usually a hardlink to
// data that is being seeded, so it is never written to: the name is moved to
// the new file, and the old inode lives on in the torrent's folder and, when
// original isn't empty, there.
//
// Interrupted at any step, lib is a complete file, old or new.
func swap(lib string, was FileID, encoded, original string) error {
	now, err := statID(lib)
	if err != nil {
		return err
	}
	if !now.same(was) {
		return errChanged
	}
	if err := os.Chmod(encoded, 0o664); err != nil {
		return err
	}
	if err := syncPath(encoded); err != nil {
		return err
	}
	if original != "" {
		if err := linkOriginal(lib, was, original); err != nil {
			return err
		}
	}
	if err := os.Rename(encoded, lib); err != nil {
		return err
	}
	return syncPath(filepath.Dir(lib))
}

func linkOriginal(lib string, was FileID, original string) error {
	if err := os.MkdirAll(filepath.Dir(original), 0o775); err != nil {
		return err
	}
	err := os.Link(lib, original)
	if !errors.Is(err, fs.ErrExist) {
		return err
	}
	// Left by an interrupted swap of this file, or an earlier release's.
	have, err := statID(original)
	if err != nil {
		return err
	}
	if have.Inode == was.Inode {
		return nil
	}
	if have.Links < 2 {
		return fmt.Errorf("%s is the last copy of another file", original)
	}
	if err := os.Remove(original); err != nil {
		return err
	}
	return os.Link(lib, original)
}

func syncPath(p string) error {
	f, err := os.Open(p)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

// originalVerdict says what to do with one file under the originals folder.
type originalVerdict int

const (
	originalKeep   originalVerdict = iota
	originalRemove                 // seeding is over, or the swap never happened
	originalReport                 // needs a person
)

// judgeOriginal never removes the last copy of anything: only a link whose
// title is in the library as another, real file goes.
func judgeOriginal(orig FileID, lib *FileID, seeding bool) originalVerdict {
	switch {
	case lib != nil && lib.Inode == orig.Inode:
		return originalRemove // not swapped (yet); the library has this file
	case seeding:
		return originalKeep
	case lib == nil || lib.Size == 0:
		return originalReport
	case orig.Links > 1:
		// Not in qBittorrent, yet its data is still somewhere.
		return originalReport
	}
	return originalRemove
}

// fileAge is how long a file has been as it is, link count changes included.
func fileAge(fi os.FileInfo, now time.Time) time.Duration {
	st := fi.Sys().(*syscall.Stat_t)
	return now.Sub(time.Unix(st.Ctim.Sec, st.Ctim.Nsec))
}

func freeBytes(path string) (int64, error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return 0, err
	}
	return int64(st.Bavail) * st.Bsize, nil
}
