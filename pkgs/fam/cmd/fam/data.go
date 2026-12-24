package main

import (
	"encoding/csv"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"
	"text/tabwriter"
	"unicode/utf8"
)

type dataSource struct {
	Kind      string   `json:"kind"`
	File      string   `json:"file"`
	SizeBytes int64    `json:"sizeBytes"`
	Databases []string `json:"databases"`
	Note      string   `json:"note"`
}

type dataResult struct {
	Source    string     `json:"source"`
	Columns   []string   `json:"columns"`
	Rows      [][]string `json:"rows"`
	Text      string     `json:"text"`
	Truncated bool       `json:"truncated"`
	Note      string     `json:"note"`
}

// fam data <app>                 what it stores
// fam data <app> "<sql>"         run a read-only query (- reads it from stdin)
func cmdData(g globals, args []string) error {
	name, rest, err := one(args, "app")
	if err != nil {
		return err
	}
	fs := flag.NewFlagSet("data", flag.ContinueOnError)
	file := fs.String("file", "", "SQLite: which file (when the app has several)")
	db := fs.String("db", "", "Postgres: which database (default postgres)")
	user := fs.String("user", "", "Postgres: which user (default postgres)")
	limit := fs.Int("limit", 0, "rows to show (default 200, at most 2000)")
	format := fs.String("format", "table", "table, csv or json")
	// The query may come before or after the flags.
	var sql []string
	for len(rest) > 0 {
		if err := parse(fs, rest); err != nil {
			return err
		}
		if rest = fs.Args(); len(rest) > 0 {
			sql, rest = append(sql, rest[0]), rest[1:]
		}
	}
	if *format != "table" && *format != "csv" && *format != "json" {
		return fmt.Errorf("--format is table, csv or json, not %q", *format)
	}
	path := "/v1/apps/" + url.PathEscape(name) + "/data"
	if len(sql) == 0 {
		var r struct {
			Sources []dataSource `json:"sources"`
		}
		if err := api(g, "GET", path, nil, &r); err != nil {
			return err
		}
		return printSources(name, r.Sources)
	}
	q := strings.Join(sql, " ")
	if q == "-" {
		b, err := io.ReadAll(os.Stdin)
		if err != nil {
			return err
		}
		q = string(b)
	}
	var r dataResult
	body := map[string]any{"sql": q, "file": *file, "database": *db, "user": *user, "limit": *limit}
	if err := api(g, "POST", path+"/query", body, &r); err != nil {
		return err
	}
	switch {
	case *format == "json":
		e := json.NewEncoder(os.Stdout)
		e.SetIndent("", "  ")
		return e.Encode(r)
	case r.Text != "":
		fmt.Print(r.Text)
	case *format == "csv":
		w := csv.NewWriter(os.Stdout)
		_ = w.Write(r.Columns)
		_ = w.WriteAll(r.Rows)
	default:
		printTable(r.Columns, r.Rows)
	}
	if r.Note != "" {
		fmt.Fprintf(os.Stderr, "(%s: %s)\n", r.Source, r.Note)
	}
	return nil
}

func printSources(app string, srcs []dataSource) error {
	if len(srcs) == 0 {
		fmt.Printf("%s has no SQLite files in its volumes and isn't a Postgres.\n", app)
		return nil
	}
	for _, s := range srcs {
		switch {
		case s.Kind == "sqlite":
			fmt.Printf("sqlite    %s  (%s)\n", s.File, size(s.SizeBytes))
		case s.Note != "":
			fmt.Printf("postgres  %s\n", s.Note)
		default:
			fmt.Printf("postgres  databases: %s\n", strings.Join(s.Databases, ", "))
		}
	}
	fmt.Printf("\nfam data %s \"select ...\" runs a read-only query (.tables or \\dt lists the tables).\n", app)
	return nil
}

func printTable(cols []string, rows [][]string) {
	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	cell := func(s string) string {
		s = strings.NewReplacer("\n", `\n`, "\t", " ", "\r", "").Replace(s)
		if utf8.RuneCountInString(s) > 60 {
			s = string([]rune(s)[:59]) + "…"
		}
		return s
	}
	line := func(r []string) {
		for i, c := range r {
			if i > 0 {
				fmt.Fprint(w, "\t")
			}
			fmt.Fprint(w, cell(c))
		}
		fmt.Fprintln(w)
	}
	if len(cols) > 0 {
		line(cols)
		dash := make([]string, len(cols))
		for i, c := range cols {
			dash[i] = strings.Repeat("-", max(3, min(60, utf8.RuneCountInString(c))))
		}
		line(dash)
	}
	for _, r := range rows {
		line(r)
	}
	_ = w.Flush()
}

func size(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d bytes", n)
}
