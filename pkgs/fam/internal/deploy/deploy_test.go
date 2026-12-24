package deploy

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

type tf struct {
	name, body, link string
	typ              byte
}

func tarball(t *testing.T, files ...tf) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for _, f := range files {
		h := &tar.Header{Name: f.name, Mode: 0o644, Typeflag: f.typ, Linkname: f.link}
		if f.typ == 0 {
			h.Typeflag = tar.TypeReg
			h.Size = int64(len(f.body))
		}
		if f.typ == tar.TypeDir {
			h.Mode = 0o755
		}
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		if h.Typeflag == tar.TypeReg {
			_, _ = tw.Write([]byte(f.body))
		}
	}
	tw.Close()
	gz.Close()
	return &buf
}

func TestExtractStripsArchiveWrapper(t *testing.T) {
	dir := t.TempDir()
	err := Extract(tarball(t,
		tf{name: "blog/", typ: tar.TypeDir},
		tf{name: "blog/Dockerfile", body: "FROM x"},
		tf{name: "blog/deploy/app.yaml", body: "port: 80"},
	), dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "deploy", "app.yaml")); err != nil {
		t.Fatal("the archive's <repo>/ wrapper must be stripped")
	}
}

func TestExtractKeepsTopLevelFiles(t *testing.T) {
	dir := t.TempDir()
	if err := Extract(tarball(t, tf{name: "Dockerfile", body: "x"}, tf{name: "src/a", body: "y"}), dir); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "src", "a")); err != nil {
		t.Fatal("a plain directory must not be mistaken for an archive wrapper")
	}
}

func TestExtractRefusesEscapes(t *testing.T) {
	cases := map[string][]tf{
		"dotdot":           {{name: "../../etc/evil", body: "x"}, {name: "a", body: "y"}},
		"absolute symlink": {{name: "a", body: "y"}, {name: "l", typ: tar.TypeSymlink, link: "/etc/passwd"}},
		"relative symlink": {{name: "a", body: "y"}, {name: "d/l", typ: tar.TypeSymlink, link: "../../x"}},
		"device":           {{name: "a", body: "y"}, {name: "dev", typ: tar.TypeChar}},
	}
	for name, files := range cases {
		parent := t.TempDir()
		dir := filepath.Join(parent, "repo")
		_ = os.Mkdir(dir, 0o755)
		err := Extract(tarball(t, files...), dir)
		if name == "dotdot" {
			// path.Clean("/"+name) pins it inside: it lands at repo/etc/evil.
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
			if _, err := os.Stat(filepath.Join(parent, "etc")); err == nil {
				t.Fatal("dotdot escaped the context")
			}
			continue
		}
		if err == nil {
			t.Errorf("%s: expected a refusal", name)
		}
	}
}

func TestHashIgnoresDeployConfig(t *testing.T) {
	dir := t.TempDir()
	write := func(p, s string) {
		_ = os.MkdirAll(filepath.Dir(filepath.Join(dir, p)), 0o755)
		_ = os.WriteFile(filepath.Join(dir, p), []byte(s), 0o644)
	}
	write("Dockerfile", "FROM x")
	write("main.go", "package main")
	write("deploy/app.yaml", "port: 80")
	a, _ := HashInputs(dir, "Dockerfile")
	write("deploy/app.yaml", "port: 81")
	write(".forgejo/workflows/deploy.yml", "x")
	b, _ := HashInputs(dir, "Dockerfile")
	if a != b {
		t.Fatal("a deploy-config-only change must reuse the image")
	}
	write("main.go", "package main // changed")
	c, _ := HashInputs(dir, "Dockerfile")
	if c == b {
		t.Fatal("a source change must rebuild")
	}
}

func TestLoadAppFiles(t *testing.T) {
	dir := t.TempDir()
	_ = os.MkdirAll(filepath.Join(dir, "deploy"), 0o755)
	_ = os.WriteFile(filepath.Join(dir, "deploy", "app.yaml"), []byte("port: 3000\nenv: {A: b}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "deploy", "worker.app.yaml"), []byte("image: docker.io/library/redis:7\nport: 6379\naccess: private\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "deploy", "notes.yaml"), []byte("not: ours"), 0o644)
	apps, err := LoadAppFiles(dir, "Blog")
	if err != nil {
		t.Fatal(err)
	}
	if len(apps) != 2 || apps[0].Name != "blog" || apps[1].Name != "worker" {
		t.Fatalf("%+v", apps)
	}
	if apps[0].Build == nil || apps[0].Build.Dockerfile != "Dockerfile" || apps[0].Spec["port"] != float64(3000) {
		t.Fatalf("defaults: %+v", apps[0])
	}
	if apps[1].Build != nil || apps[1].Image != "docker.io/library/redis:7" {
		t.Fatalf("image app: %+v", apps[1])
	}
	_ = os.WriteFile(filepath.Join(dir, "deploy", "bad.app.yaml"), []byte("build: {context: ../..}\n"), 0o644)
	if _, err := LoadAppFiles(dir, "blog"); err == nil {
		t.Fatal("build paths outside the repository must be refused")
	}
}

func TestVerify(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	var issuer string
	mux := http.NewServeMux()
	mux.HandleFunc("/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"issuer": issuer, "jwks_uri": issuer + "/jwks",
			"id_token_signing_alg_values_supported": []string{"RS256"}})
	})
	mux.HandleFunc("/jwks", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: &key.PublicKey, KeyID: "k", Algorithm: "RS256", Use: "sig"}}})
	})
	srv := httptest.NewServer(mux)
	defer srv.Close()
	issuer = srv.URL

	mint := func(aud string, exp time.Duration, extra map[string]any) string {
		sig, _ := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, (&jose.SignerOptions{}).WithHeader("kid", "k"))
		c := map[string]any{"repository": "bob/blog", "repository_owner": "bob", "ref": "refs/heads/main", "sha": "0123456789abcdef", "run_number": "7"}
		for k, v := range extra {
			c[k] = v
		}
		now := time.Now()
		tok, _ := jwt.Signed(sig).Claims(jwt.Claims{Issuer: issuer, Audience: jwt.Audience{aud},
			IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(exp))}).Claims(c).Serialize()
		return tok
	}
	v := &Verifier{Issuer: issuer, Audience: "https://fam", Branch: "main", Tenants: map[string]bool{"bob": true}}
	ctx := context.Background()

	c, err := v.Verify(ctx, mint("https://fam", time.Minute, nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.RepoName() != "blog" || c.Run() != 7 {
		t.Fatalf("%+v", c)
	}
	bad := map[string]string{
		"wrong audience": mint("https://elsewhere", time.Minute, nil),
		"expired":        mint("https://fam", -time.Minute, nil),
		"branch":         mint("https://fam", time.Minute, map[string]any{"ref": "refs/heads/dev"}),
		"not a tenant":   mint("https://fam", time.Minute, map[string]any{"repository": "eve/x", "repository_owner": "eve"}),
		"owner mismatch": mint("https://fam", time.Minute, map[string]any{"repository": "alice/x"}),
		"garbage":        "eyJhbGciOiJub25lIn0.e30.",
	}
	for name, tok := range bad {
		if _, err := v.Verify(ctx, tok); err == nil || !errors.Is(err, ErrUnauthorized) {
			t.Errorf("%s: expected unauthorized, got %v", name, err)
		} else if strings.Contains(name, "branch") && !strings.Contains(err.Error(), "only pushes to main") {
			t.Errorf("branch: unhelpful error %v", err)
		}
	}
}

func TestMayReplace(t *testing.T) {
	af := &AppFile{Name: "web", File: "deploy/app.yaml"}
	claims := func(repo string, run float64) *CIClaims { return &CIClaims{Repository: repo, RunNumber: run} }
	ann := func(repo, run string) map[string]string { return map[string]string{repoKey: repo, runNumberKey: run} }
	for _, c := range []struct {
		name    string
		cur     map[string]string
		claims  *CIClaims
		wantErr string
	}{
		{"newer run, same repository", ann("bob/site", "4"), claims("bob/site", 5), ""},
		{"older run, same repository", ann("bob/site", "9"), claims("bob/site", 5), "superseded"},
		{"another repository's app", ann("bob/site", "1"), claims("bob/blog", 50), "already deployed from bob/site"},
		// Run numbers count per repository: a higher one elsewhere means nothing.
		{"another repository's app, lower run", ann("bob/site", "90"), claims("bob/blog", 5), "already deployed from bob/site"},
		{"deployed before repositories were recorded", map[string]string{}, claims("bob/blog", 1), ""},
	} {
		err := mayReplace(c.cur, af, c.claims)
		if c.wantErr == "" && err != nil || c.wantErr != "" && (err == nil || !strings.Contains(err.Error(), c.wantErr)) {
			t.Errorf("%s: got %v, want %q", c.name, err, c.wantErr)
		}
	}
}
