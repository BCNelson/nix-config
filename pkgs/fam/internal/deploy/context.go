package deploy

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
)

// Limits on what a CI job may upload.
const (
	MaxContextBytes = 512 << 20 // uncompressed
	MaxContextFiles = 50000
)

// Extract unpacks a gzipped tarball into dir. Only regular files,
// directories and symlinks that stay inside dir are allowed; a single
// top-level directory (Forgejo's archive endpoint adds "<repo>/") is
// stripped.
func Extract(r io.Reader, dir string) error {
	gz, err := gzip.NewReader(r)
	if err != nil {
		return fmt.Errorf("not a gzipped tarball: %w", err)
	}
	tr := tar.NewReader(gz)
	type entry struct {
		hdr  *tar.Header
		data []byte
	}
	var entries []entry
	var total int64
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("reading tarball: %w", err)
		}
		if h.Typeflag == tar.TypeXGlobalHeader {
			continue // git archive's pax header
		}
		if len(entries) >= MaxContextFiles {
			return fmt.Errorf("more than %d files", MaxContextFiles)
		}
		var data []byte
		if h.Typeflag == tar.TypeReg {
			total += h.Size
			if total > MaxContextBytes {
				return fmt.Errorf("context is larger than %d MiB", MaxContextBytes>>20)
			}
			data, err = io.ReadAll(io.LimitReader(tr, h.Size))
			if err != nil {
				return err
			}
		}
		entries = append(entries, entry{h, data})
	}

	names := make([]string, len(entries))
	dirs := make([]bool, len(entries))
	for i, e := range entries {
		names[i], dirs[i] = e.hdr.Name, e.hdr.Typeflag == tar.TypeDir
	}
	strip := commonTopDir(names, dirs)
	for _, e := range entries {
		name := strings.TrimPrefix(path.Clean("/"+e.hdr.Name), "/")
		if strip != "" {
			name = strings.TrimPrefix(strings.TrimPrefix(name, strip), "/")
		}
		if name == "" || name == "." {
			continue
		}
		target := filepath.Join(dir, filepath.FromSlash(name))
		if !inside(dir, target) {
			return fmt.Errorf("%s escapes the context", e.hdr.Name)
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		switch e.hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			mode := fs.FileMode(0o644)
			if e.hdr.Mode&0o111 != 0 {
				mode = 0o755
			}
			if err := os.WriteFile(target, e.data, mode); err != nil {
				return err
			}
		case tar.TypeSymlink:
			dest := e.hdr.Linkname
			resolved := dest
			if !filepath.IsAbs(dest) {
				resolved = filepath.Join(filepath.Dir(target), dest)
			}
			if filepath.IsAbs(dest) || !inside(dir, resolved) {
				return fmt.Errorf("symlink %s -> %s points outside the context", e.hdr.Name, dest)
			}
			if err := os.Symlink(dest, target); err != nil {
				return err
			}
		default:
			return fmt.Errorf("%s: unsupported file type %q", e.hdr.Name, string(e.hdr.Typeflag))
		}
	}
	return nil
}

func inside(dir, p string) bool {
	rel, err := filepath.Rel(dir, p)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

// commonTopDir returns the one directory every entry lives under, or "".
// A repository always has deploy/ at its top, so a context that is entirely
// inside one directory is an archive's "<repo>/" wrapper, never the repo.
func commonTopDir(names []string, isDir []bool) string {
	top := ""
	for i, raw := range names {
		n := strings.TrimPrefix(path.Clean("/"+raw), "/")
		if n == "" {
			continue
		}
		first, rest, _ := strings.Cut(n, "/")
		if rest == "" && !isDir[i] {
			return "" // a file at the top level
		}
		if top == "" {
			top = first
		} else if first != top {
			return ""
		}
	}
	return top
}

// HashInputs hashes what a build depends on: every file under ctxDir except
// the ones that only configure the deploy (deploy/, .forgejo/, .git/), plus
// the Dockerfile's name. Two commits that differ only in deploy config hash
// the same, so famd reuses the image instead of building.
func HashInputs(ctxDir, dockerfile string) (string, error) {
	h := sha256.New()
	fmt.Fprintf(h, "dockerfile=%s\n", dockerfile)
	var files []string
	err := filepath.WalkDir(ctxDir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(ctxDir, p)
		rel = filepath.ToSlash(rel)
		if d.IsDir() {
			switch rel {
			case ".git", "deploy", ".forgejo", ".github":
				return filepath.SkipDir
			}
			return nil
		}
		files = append(files, rel)
		return nil
	})
	if err != nil {
		return "", err
	}
	sort.Strings(files)
	for _, rel := range files {
		p := filepath.Join(ctxDir, filepath.FromSlash(rel))
		info, err := os.Lstat(p)
		if err != nil {
			return "", err
		}
		fmt.Fprintf(h, "%s %o\n", rel, info.Mode()&(fs.ModeSymlink|0o111))
		if info.Mode()&fs.ModeSymlink != 0 {
			dest, _ := os.Readlink(p)
			fmt.Fprintf(h, "-> %s\n", dest)
			continue
		}
		f, err := os.Open(p)
		if err != nil {
			return "", err
		}
		_, err = io.Copy(h, f)
		f.Close()
		if err != nil {
			return "", err
		}
		h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
