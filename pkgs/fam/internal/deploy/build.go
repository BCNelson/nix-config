package deploy

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/google/go-containerregistry/pkg/name"
	v1 "github.com/google/go-containerregistry/pkg/v1"
	"github.com/google/go-containerregistry/pkg/v1/layout"
	"github.com/google/go-containerregistry/pkg/v1/remote"
	bk "github.com/moby/buildkit/client"
	"github.com/opencontainers/go-digest"
	"github.com/tonistiigi/fsutil"
)

// Registry is where famd pushes images and where nodes pull them from.
// Builders cannot reach it (tenant network policy): famd receives each image
// from the builder and pushes it itself, so a tenant's RUN step can never
// write to another tenant's repository.
type Registry struct {
	PushHost string // host:port famd pushes to (plain HTTP, cluster-internal)
	PullHost string // the name pods use; containerd mirrors it to PushHost
}

func (r Registry) repo(tenant, app string) string { return tenant + "/" + app }

func (r Registry) tag(tenant, app, tag string) (name.Tag, error) {
	return name.NewTag(fmt.Sprintf("%s/%s:%s", r.PushHost, r.repo(tenant, app), tag), name.Insecure)
}

func (r Registry) pullRef(tenant, app string, d v1.Hash) string {
	return fmt.Sprintf("%s/%s@%s", r.PullHost, r.repo(tenant, app), d)
}

// BuildResult says what image an app file resolved to.
type BuildResult struct {
	Image  string
	Reused bool // an image for identical inputs already existed
}

// BuildImage builds af in the tenant's builder (BuildKit at addr), unless an image
// for the same inputs is already in the registry.
func BuildImage(ctx context.Context, reg Registry, addr, tenant string, af *AppFile, repoDir, gitSHA string, emit func(Event)) (*BuildResult, error) {
	ctxDir := filepath.Join(repoDir, filepath.FromSlash(af.Build.Context))
	dockerfile := filepath.Join(ctxDir, filepath.FromSlash(af.Build.Dockerfile))
	if !inside(repoDir, ctxDir) || !inside(ctxDir, dockerfile) {
		return nil, fmt.Errorf("%s: build paths must stay inside the repository", af.File)
	}
	if _, err := os.Stat(dockerfile); err != nil {
		return nil, fmt.Errorf("%s: no %s in %s", af.File, af.Build.Dockerfile, af.Build.Context)
	}

	sum, err := HashInputs(ctxDir, af.Build.Dockerfile)
	if err != nil {
		return nil, err
	}
	ctxTag, err := reg.tag(tenant, af.Name, "ctx-"+sum[:24])
	if err != nil {
		return nil, err
	}
	if desc, err := remote.Head(ctxTag, remote.WithContext(ctx)); err == nil {
		// Config-only changes and rollbacks land here: no build at all.
		return &BuildResult{Image: reg.pullRef(tenant, af.Name, desc.Digest), Reused: true}, nil
	}

	c, err := bk.New(ctx, addr)
	if err != nil {
		return nil, fmt.Errorf("connecting to the builder: %w", err)
	}
	defer c.Close()

	ctxFS, err := fsutil.NewFS(ctxDir)
	if err != nil {
		return nil, err
	}
	dfFS, err := fsutil.NewFS(filepath.Dir(dockerfile))
	if err != nil {
		return nil, err
	}
	out, err := os.MkdirTemp(filepath.Dir(repoDir), "oci-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(out)

	status := make(chan *bk.SolveStatus)
	prog := newProgress(af.Name, emit)
	done := make(chan struct{})
	go func() { prog.consume(status); close(done) }()

	_, err = c.Solve(ctx, nil, bk.SolveOpt{
		Frontend:      "dockerfile.v0",
		FrontendAttrs: map[string]string{"filename": filepath.Base(dockerfile)},
		LocalMounts:   map[string]fsutil.FS{"context": ctxFS, "dockerfile": dfFS},
		Exports: []bk.ExportEntry{{
			Type:      bk.ExporterOCI,
			Attrs:     map[string]string{"tar": "false"},
			OutputDir: out,
		}},
	}, status)
	<-done
	if err != nil {
		return nil, fmt.Errorf("build failed: %s%s", cleanBuildError(err), prog.failureLog())
	}

	img, err := ociImage(out)
	if err != nil {
		return nil, err
	}
	if err := remote.Write(ctxTag, img, remote.WithContext(ctx)); err != nil {
		return nil, fmt.Errorf("pushing the image: %w", err)
	}
	if gitSHA != "" {
		if shaTag, err := reg.tag(tenant, af.Name, "git-"+gitSHA); err == nil {
			_ = remote.Tag(shaTag, img, remote.WithContext(ctx))
		}
	}
	d, err := img.Digest()
	if err != nil {
		return nil, err
	}
	return &BuildResult{Image: reg.pullRef(tenant, af.Name, d)}, nil
}

// ociImage reads the single image BuildKit's OCI exporter wrote.
func ociImage(dir string) (v1.Image, error) {
	p, err := layout.FromPath(dir)
	if err != nil {
		return nil, err
	}
	idx, err := p.ImageIndex()
	if err != nil {
		return nil, err
	}
	m, err := idx.IndexManifest()
	if err != nil {
		return nil, err
	}
	if len(m.Manifests) == 0 {
		return nil, fmt.Errorf("the builder exported no image")
	}
	d := m.Manifests[0]
	if d.MediaType.IsIndex() {
		inner, err := idx.ImageIndex(d.Digest)
		if err != nil {
			return nil, err
		}
		im, err := inner.IndexManifest()
		if err != nil || len(im.Manifests) == 0 {
			return nil, fmt.Errorf("the builder exported an empty index")
		}
		return inner.Image(im.Manifests[0].Digest)
	}
	return idx.Image(d.Digest)
}

func cleanBuildError(err error) string {
	msg := err.Error()
	// BuildKit wraps the useful part in layers of rpc boilerplate.
	if i := strings.LastIndex(msg, "desc = "); i >= 0 {
		msg = msg[i+len("desc = "):]
	}
	return msg
}

// progress turns BuildKit's status stream into one event per finished step,
// and keeps the tail of each step's output to explain a failure.
type progress struct {
	app  string
	emit func(Event)
	mu   sync.Mutex
	seen map[digest.Digest]bool
	logs map[digest.Digest][]string
	name map[digest.Digest]string
	fail digest.Digest
}

func newProgress(app string, emit func(Event)) *progress {
	return &progress{app: app, emit: emit, seen: map[digest.Digest]bool{},
		logs: map[digest.Digest][]string{}, name: map[digest.Digest]string{}}
}

func (p *progress) consume(ch chan *bk.SolveStatus) {
	for s := range ch {
		p.mu.Lock()
		for _, v := range s.Vertexes {
			p.name[v.Digest] = v.Name
			if v.Error != "" && p.fail == "" {
				p.fail = v.Digest
			}
			if v.Completed == nil || p.seen[v.Digest] || strings.HasPrefix(v.Name, "[internal]") {
				continue
			}
			p.seen[v.Digest] = true
			msg := v.Name
			if v.Cached {
				msg += " (cached)"
			} else if v.Started != nil {
				msg += fmt.Sprintf(" (%.1fs)", v.Completed.Sub(*v.Started).Seconds())
			}
			p.emit(Event{Stage: "build_step", App: p.app, Message: msg})
		}
		for _, l := range s.Logs {
			lines := append(p.logs[l.Vertex], strings.Split(strings.TrimRight(string(l.Data), "\n"), "\n")...)
			if len(lines) > 40 {
				lines = lines[len(lines)-40:]
			}
			p.logs[l.Vertex] = lines
		}
		p.mu.Unlock()
	}
}

func (p *progress) failureLog() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.fail == "" || len(p.logs[p.fail]) == 0 {
		return ""
	}
	return fmt.Sprintf("\n%s output (last lines):\n  %s", p.name[p.fail], strings.Join(p.logs[p.fail], "\n  "))
}
