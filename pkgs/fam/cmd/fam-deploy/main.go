// fam-deploy runs in a tenant's CI job: it gets the job's Forgejo Actions ID
// token, sends the repository at this commit to famd, and prints famd's
// progress until the apps are live (exit 0) or something failed (exit 1).
//
// The job downloads it from famd (GET /fam-deploy), so the deploy logic
// always matches the server and tenants never update their workflow.
//
// The repository comes from Forgejo's archive endpoint with the job's own
// token, so the job needs no git, no Node and no checkout action. --dir
// sends a local directory instead (tests, and jobs that already checked out).
package main

import (
	"archive/tar"
	"bufio"
	"compress/gzip"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type event struct {
	T       float64 `json:"t"`
	Stage   string  `json:"stage"`
	App     string  `json:"app"`
	Message string  `json:"message"`
	Detail  string  `json:"detail"`
	URL     string  `json:"url"`
	Result  string  `json:"result"`
}

func main() {
	famd := flag.String("famd", os.Getenv("FAMD_URL"), "famd's URL")
	dir := flag.String("dir", "", "send this directory instead of the commit's archive")
	token := flag.String("token", os.Getenv("FAM_ID_TOKEN"), "ID token (default: ask the Actions runtime)")
	flag.Parse()
	if *famd == "" {
		die("no famd URL (--famd or FAMD_URL)")
	}
	*famd = strings.TrimRight(*famd, "/")

	jwt := *token
	if jwt == "" {
		var err error
		if jwt, err = idToken(*famd); err != nil {
			die("%v", err)
		}
	}

	body, err := source(*dir)
	if err != nil {
		die("%v", err)
	}
	defer body.Close()

	req, _ := http.NewRequest(http.MethodPost, *famd+"/v1/deploy", body)
	req.Header.Set("Authorization", "Bearer "+jwt)
	req.Header.Set("Content-Type", "application/gzip")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		die("contacting famd: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		die("famd refused the deploy (%s): %s", resp.Status, strings.TrimSpace(string(msg)))
	}

	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		var e event
		if json.Unmarshal(sc.Bytes(), &e) != nil {
			continue
		}
		show(e)
		if e.Stage == "done" {
			if e.Result == "succeeded" {
				os.Exit(0)
			}
			os.Exit(1)
		}
	}
	die("the connection to famd ended before the deploy finished (it keeps going on the server; check the app's status)")
}

func show(e event) {
	app := e.App
	if app == "" {
		app = "-"
	}
	line := fmt.Sprintf("[%6.1fs] %-14s %-11s %s", e.T, app, e.Stage, e.Message)
	if e.URL != "" {
		line += " " + e.URL
	}
	fmt.Println(strings.TrimRight(line, " "))
	if e.Detail != "" && e.Stage != "image" {
		fmt.Println("           " + strings.ReplaceAll(e.Detail, "\n", "\n           "))
	}
	if e.Stage == "done" {
		fmt.Printf("deploy %s in %.1fs\n", e.Result, e.T)
	}
}

// idToken asks the Actions runtime for a token whose audience is famd
// (the job needs enable-openid-connect: true).
func idToken(audience string) (string, error) {
	reqURL, reqTok := os.Getenv("ACTIONS_ID_TOKEN_REQUEST_URL"), os.Getenv("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
	if reqURL == "" || reqTok == "" {
		return "", fmt.Errorf("no Actions ID token available: add `enable-openid-connect: true` to the job")
	}
	req, _ := http.NewRequest(http.MethodGet, reqURL+"&audience="+url.QueryEscape(audience), nil)
	req.Header.Set("Authorization", "bearer "+reqTok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("requesting an ID token: %w", err)
	}
	defer resp.Body.Close()
	var out struct {
		Value string `json:"value"`
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(resp.Body).Decode(&out) != nil || out.Value == "" {
		return "", fmt.Errorf("requesting an ID token: %s", resp.Status)
	}
	return out.Value, nil
}

// source is the repository as a gzipped tarball.
func source(dir string) (io.ReadCloser, error) {
	if dir != "" {
		pr, pw := io.Pipe()
		go func() { pw.CloseWithError(tarDir(dir, pw)) }()
		return pr, nil
	}
	server, repo, sha := os.Getenv("GITHUB_SERVER_URL"), os.Getenv("GITHUB_REPOSITORY"), os.Getenv("GITHUB_SHA")
	tok := os.Getenv("FORGEJO_TOKEN")
	if server == "" || repo == "" || sha == "" {
		return nil, fmt.Errorf("not in an Actions job (no GITHUB_SERVER_URL/REPOSITORY/SHA); use --dir")
	}
	req, _ := http.NewRequest(http.MethodGet, fmt.Sprintf("%s/api/v1/repos/%s/archive/%s.tar.gz", server, repo, sha), nil)
	if tok != "" {
		req.Header.Set("Authorization", "token "+tok)
	}
	c := &http.Client{Timeout: 5 * time.Minute}
	resp, err := c.Do(req)
	if err != nil {
		return nil, fmt.Errorf("downloading the repository: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("downloading the repository: %s (private repos need env FORGEJO_TOKEN: ${{ forgejo.token }})", resp.Status)
	}
	return resp.Body, nil
}

func tarDir(dir string, w io.Writer) error {
	gz := gzip.NewWriter(w)
	tw := tar.NewWriter(gz)
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		if rel == "." {
			return nil
		}
		if d.IsDir() && d.Name() == ".git" {
			return filepath.SkipDir
		}
		info, err := os.Lstat(p)
		if err != nil {
			return err
		}
		link := ""
		if info.Mode()&fs.ModeSymlink != 0 {
			link, _ = os.Readlink(p)
		}
		h, err := tar.FileInfoHeader(info, link)
		if err != nil {
			return err
		}
		h.Name = filepath.ToSlash(rel)
		if d.IsDir() {
			h.Name += "/"
		}
		if err := tw.WriteHeader(h); err != nil {
			return err
		}
		if info.Mode().IsRegular() {
			f, err := os.Open(p)
			if err != nil {
				return err
			}
			_, err = io.Copy(tw, f)
			f.Close()
			return err
		}
		return nil
	})
	if err != nil {
		return err
	}
	if err := tw.Close(); err != nil {
		return err
	}
	return gz.Close()
}

func die(f string, a ...any) {
	fmt.Fprintf(os.Stderr, "fam-deploy: "+f+"\n", a...)
	os.Exit(1)
}
