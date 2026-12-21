// Command silo-requests-holyarrs is a Silo request_router.v1 plugin that
// turns Silo requests into HolyArrs asks, each in the requester's own
// HolyArrs name. Silo says who asked by account id; the plugin finds that
// account's OIDC subject in Silo, and HolyArrs (patched, see
// pkgs/holyarrs/key-for-person.patch) acts for the person who signs in to
// it with the same subject.
package main

import (
	"context"
	_ "embed"
	"strings"
	"time"

	pluginv1 "github.com/Silo-Server/silo-plugin-sdk/pkg/pluginproto/silo/plugin/v1"
	"github.com/Silo-Server/silo-plugin-sdk/pkg/pluginsdk/runtime"
)

// version is set at build time (-X main.version) and overrides the
// manifest's, so Silo sees each build as its own version.
var version string

//go:embed manifest.json
var manifestJSON []byte

func main() {
	r := &router{now: time.Now}
	runtime.ServeManifestWithOptions(manifestJSON, version,
		runtime.CapabilityServers{RequestRouter: r},
		runtime.WithConfigure(func(_ context.Context, entries []*pluginv1.ConfigEntry) error {
			// Missing settings are not an error: a fresh install has none,
			// and requests then fail saying what to set.
			for _, e := range entries {
				if e.GetKey() != "silo" {
					continue
				}
				m := e.GetValue().AsMap()
				str := func(k string) string { v, _ := m[k].(string); return strings.TrimSpace(v) }
				r.silo.Store(newSilo(str("silo_url"), str("api_key"), str("oidc_issuer")))
			}
			return nil
		}),
	)
}
