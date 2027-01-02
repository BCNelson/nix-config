// Command recast shrinks the media library: it encodes what HolyArrs imports
// to AV1, swaps the encode in under the same name, shows the original as a
// second version in Silo while qBittorrent seeds it, and deletes the torrent
// once its seed goals are met. See README.md.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"sort"
	"syscall"
	"text/tabwriter"
	"time"
)

func main() {
	commands := map[string]func(*Config) error{
		"serve": serve, "status": showStatus, "metrics": showMetrics,
		"check-config": func(*Config) error { return nil },
	}
	if len(os.Args) != 3 || commands[os.Args[1]] == nil {
		fmt.Fprintln(os.Stderr, "usage: recast serve|status|metrics|check-config CONFIG")
		os.Exit(2)
	}
	cfg, err := loadConfig(os.Args[2])
	if err == nil {
		err = commands[os.Args[1]](cfg)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "recast:", err)
		os.Exit(1)
	}
}

func serve(cfg *Config) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	st, err := openStore(cfg.StateDir)
	if err != nil {
		return err
	}
	d := newDaemon(cfg, st)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(d.snapshot())
	})
	srv := &http.Server{Addr: cfg.Listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	failed := make(chan error, 1)
	go func() { failed <- srv.ListenAndServe() }()
	go func() {
		<-ctx.Done()
		_ = srv.Close()
	}()
	slog.Info("started", "dry_run", cfg.DryRun)
	ran := make(chan error, 1)
	go func() { ran <- d.run(ctx) }()
	select {
	case err := <-ran:
		return err
	case err := <-failed:
		if ctx.Err() != nil {
			return <-ran
		}
		return err
	}
}

func gb(n int64) string { return fmt.Sprintf("%.1f GB", float64(n)/1e9) }

func getStatus(cfg *Config) (s Status, err error) {
	resp, err := http.Get("http://" + cfg.Listen + "/status")
	if err != nil {
		return s, err
	}
	defer resp.Body.Close()
	return s, json.NewDecoder(resp.Body).Decode(&s)
}

func showMetrics(cfg *Config) error {
	s, err := getStatus(cfg)
	if err != nil {
		return err
	}
	return writeMetrics(os.Stdout, s, time.Duration(cfg.PollSeconds)*time.Second)
}

func showStatus(cfg *Config) error {
	s, err := getStatus(cfg)
	if err != nil {
		return err
	}
	if s.DryRun {
		fmt.Println("DRY RUN: nothing is encoded or deleted")
	}
	if s.At.IsZero() {
		fmt.Println("first look at the library still running")
	} else {
		fmt.Println("last look:", s.At.Format(time.DateTime), " free:", gb(s.FreeBytes))
	}
	if s.LastError != "" {
		fmt.Println("last error:", s.LastError)
	}
	if s.Encoding != "" {
		fmt.Println("encoding:", s.Encoding)
	}
	fmt.Printf("encoded so far: %d files, %s -> %s\n\n", s.Encodes, gb(s.Before), gb(s.After))

	names := map[int]string{prioShrink: "shrink", prioNew: "seeding now", prioBackfill: "backfill", prioStale: "backfill, pinned by an old folder"}
	count, size := map[int]int{}, map[int]int64{}
	for _, j := range s.Queue {
		count[j.Prio]++
		size[j.Prio] += j.Size
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, "WOULD ENCODE\tFILES\tSIZE NOW")
	for _, p := range []int{prioShrink, prioNew, prioBackfill, prioStale} {
		off := ""
		if p >= prioBackfill && !s.BackfillOn {
			off = " (off)"
		}
		fmt.Fprintf(w, "%s%s\t%d\t%s\n", names[p], off, count[p], gb(size[p]))
	}
	fmt.Fprintln(w, "\nLEFT ALONE\tFILES")
	var why []string
	for k := range s.Skipped {
		why = append(why, k)
	}
	sort.Strings(why)
	for _, k := range why {
		fmt.Fprintf(w, "%s\t%d\n", k, s.Skipped[k])
	}
	w.Flush()

	var del, stuck []TorrentView
	var delSize int64
	for _, t := range s.Torrents {
		if t.Delete {
			del = append(del, t)
			delSize += t.Size
		}
		if t.Stuck {
			stuck = append(stuck, t)
		}
	}
	fmt.Printf("\nTORRENTS: %d, ready to delete: %d (%s), stuck: %d\n", len(s.Torrents), len(del), gb(delSize), len(stuck))
	for _, t := range del {
		fmt.Printf("  delete  %s  [%s]\n", t.Name, t.Reason)
	}
	for _, t := range stuck {
		fmt.Printf("  stuck   %s  [%s]\n", t.Name, t.Reason)
	}
	for _, f := range s.Failed {
		fmt.Println("  failed ", f)
	}
	for _, f := range s.Review {
		fmt.Println("  review ", f)
	}
	return nil
}
