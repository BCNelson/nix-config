package portal

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"fam/internal/data"
)

type queryArg struct {
	Tenant   string `json:"tenant,omitempty" jsonschema:"tenant; optional if you belong to only one"`
	App      string `json:"app" jsonschema:"the app whose data to read: the app itself for SQLite, or its database app (e.g. db) for Postgres"`
	SQL      string `json:"sql" jsonschema:"the query; SQLite also takes .tables and .schema, Postgres \\dt and \\d <table>"`
	File     string `json:"file,omitempty" jsonschema:"SQLite: which file, as data_sources lists it; optional when there is only one"`
	Database string `json:"database,omitempty" jsonschema:"Postgres: which database, default postgres"`
	User     string `json:"user,omitempty" jsonschema:"Postgres: which user, default postgres"`
	Limit    int    `json:"limit,omitempty" jsonschema:"rows to return, default 200, at most 2000"`
}

func (q queryArg) query() data.Query {
	return data.Query{SQL: q.SQL, File: q.File, Database: q.Database, User: q.User, Limit: q.Limit}
}

var errNoData = errors.New("data access isn't turned on in this famd")

func (p *Portal) addData(s *mcp.Server, ro *mcp.ToolAnnotations) {
	mcp.AddTool(s, &mcp.Tool{Name: "data_sources", Annotations: ro,
		Description: "What an app has stored that query_data can read: the SQLite files in its volumes (with sizes), or, for a Postgres app, its databases. Call it first."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in appArg) (*mcp.CallToolResult, any, error) {
			t, g, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			srcs, err := p.dataSources(ctx, t, in.App, g.User)
			return nil, map[string]any{"sources": srcs}, err
		})

	mcp.AddTool(s, &mcp.Tool{Name: "query_data", Annotations: ro,
		Description: "Run a read-only SQL query against an app's live data (SQLite in its volumes, or a Postgres app) and get the rows back. " +
			"Use it to see what the app actually stored when debugging. It can't change anything: to fix data, change the app's code or ask the person. " +
			"Results are the family's real data: show only what's needed."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in queryArg) (*mcp.CallToolResult, any, error) {
			t, g, err := p.tenant(ctx, in.Tenant)
			if err != nil {
				return nil, nil, err
			}
			res, err := p.query(ctx, t, in.App, g.User, in.query())
			return nil, res, err
		})
}

func (p *Portal) dataSources(ctx context.Context, tenant, app, user string) ([]data.Source, error) {
	if p.Data == nil {
		return nil, errNoData
	}
	p.log().Info("data sources", "tenant", tenant, "app", app, "user", user)
	srcs, err := p.Data.Sources(ctx, tenant, app)
	if srcs == nil {
		srcs = []data.Source{}
	}
	return srcs, err
}

func (p *Portal) query(ctx context.Context, tenant, app, user string, q data.Query) (*data.Result, error) {
	if p.Data == nil {
		return nil, errNoData
	}
	res, err := p.Data.Run(ctx, tenant, app, q)
	// Who read what, for the admin; the rows themselves are not logged.
	attrs := []any{"tenant", tenant, "app", app, "user", user, "sql", clip(q.SQL, 500)}
	if err != nil {
		p.log().Info("data query failed", append(attrs, "err", err)...)
	} else {
		p.log().Info("data query", append(attrs, "source", res.Source, "rows", len(res.Rows))...)
	}
	return res, err
}

func (p *Portal) dataRoutes(mux *http.ServeMux, wrap func(http.Handler) http.Handler) {
	mux.Handle("GET /v1/apps/{app}/data", wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t, g, err := p.tenant(r.Context(), r.URL.Query().Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		srcs, err := p.dataSources(r.Context(), t, r.PathValue("app"), g.User)
		if err != nil {
			apiError(w, http.StatusBadRequest, err)
			return
		}
		writeJSON(w, map[string]any{"sources": srcs})
	})))
	mux.Handle("POST /v1/apps/{app}/data/query", wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t, g, err := p.tenant(r.Context(), r.URL.Query().Get("tenant"))
		if err != nil {
			apiError(w, http.StatusForbidden, err)
			return
		}
		var in queryArg
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&in); err != nil {
			apiError(w, http.StatusBadRequest, err)
			return
		}
		res, err := p.query(r.Context(), t, r.PathValue("app"), g.User, in.query())
		if err != nil {
			apiError(w, http.StatusBadRequest, err)
			return
		}
		writeJSON(w, res)
	})))
}

func (p *Portal) log() *slog.Logger {
	if p.Log != nil {
		return p.Log
	}
	return slog.Default()
}

func clip(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) > n {
		return s[:n] + "…"
	}
	return s
}
