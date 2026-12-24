// fam-testissuer stands in for Forgejo's Actions OIDC issuer in VM tests:
//
//	fam-testissuer serve --addr 127.0.0.1:9900 --key /tmp/key.pem
//	fam-testissuer mint --key /tmp/key.pem --issuer http://127.0.0.1:9900 \
//	    --audience https://fam.apps.test --claims '{"repository":"bob/blog",...}'
//
// It is built only for tests (see the familyCluster VM test).
package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"sync"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: fam-testissuer serve|mint ...")
		os.Exit(2)
	}
	fs := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	keyPath := fs.String("key", "", "PEM private key (created if missing)")
	addr := fs.String("addr", "127.0.0.1:9900", "serve: listen address")
	issuer := fs.String("issuer", "", "issuer URL")
	audience := fs.String("audience", "", "mint: audience")
	claims := fs.String("claims", "{}", "mint: extra claims as JSON")
	userFile := fs.String("idp-user-file", "", "serve: act as an OIDC login provider too, signing in the user in this JSON file (re-read on every login)")
	_ = fs.Parse(os.Args[2:])
	key := loadKey(*keyPath)

	switch os.Args[1] {
	case "serve":
		jwks := jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: &key.PublicKey, KeyID: "test", Algorithm: "RS256", Use: "sig"}}}
		http.HandleFunc("/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"issuer": *issuer, "jwks_uri": *issuer + "/jwks",
				"authorization_endpoint": *issuer + "/authorize", "token_endpoint": *issuer + "/token",
				"id_token_signing_alg_values_supported": []string{"RS256"},
				"response_types_supported":              []string{"code"},
				"subject_types_supported":               []string{"public"},
			})
		})
		if *userFile != "" {
			idp(key, *issuer, *userFile)
		}
		http.HandleFunc("/jwks", func(w http.ResponseWriter, _ *http.Request) { _ = json.NewEncoder(w).Encode(jwks) })
		fmt.Println("serving", *addr)
		panic(http.ListenAndServe(*addr, nil))
	case "mint":
		sig, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key},
			(&jose.SignerOptions{}).WithType("JWT").WithHeader("kid", "test"))
		check(err)
		extra := map[string]any{}
		check(json.Unmarshal([]byte(*claims), &extra))
		now := time.Now()
		std := jwt.Claims{Issuer: *issuer, Audience: jwt.Audience{*audience}, Subject: "repo:test",
			IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(10 * time.Minute))}
		tok, err := jwt.Signed(sig).Claims(std).Claims(extra).Serialize()
		check(err)
		fmt.Print(tok)
	}
}

// idp is a stand-in for Authentik's authorization code flow: /authorize
// approves at once as the user in userFile, /token checks PKCE and returns
// an ID token.
func idp(key *rsa.PrivateKey, issuer, userFile string) {
	type grant struct {
		client, nonce, challenge string
		user                     map[string]any
	}
	var mu sync.Mutex
	codes := map[string]grant{}
	http.HandleFunc("/authorize", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if q.Get("code_challenge_method") != "S256" || q.Get("code_challenge") == "" {
			http.Error(w, "PKCE (S256) required", http.StatusBadRequest)
			return
		}
		b, err := os.ReadFile(userFile)
		if err != nil {
			http.Error(w, "nobody to sign in", http.StatusForbidden)
			return
		}
		user := map[string]any{}
		if err := json.Unmarshal(b, &user); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		c := make([]byte, 16)
		_, _ = rand.Read(c)
		code := base64.RawURLEncoding.EncodeToString(c)
		mu.Lock()
		codes[code] = grant{q.Get("client_id"), q.Get("nonce"), q.Get("code_challenge"), user}
		mu.Unlock()
		u, _ := url.Parse(q.Get("redirect_uri"))
		v := u.Query()
		v.Set("code", code)
		v.Set("state", q.Get("state"))
		u.RawQuery = v.Encode()
		http.Redirect(w, r, u.String(), http.StatusFound)
	})
	http.HandleFunc("/token", func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		mu.Lock()
		g, ok := codes[r.Form.Get("code")]
		delete(codes, r.Form.Get("code"))
		mu.Unlock()
		sum := sha256.Sum256([]byte(r.Form.Get("code_verifier")))
		if !ok || base64.RawURLEncoding.EncodeToString(sum[:]) != g.challenge {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte(`{"error":"invalid_grant"}`))
			return
		}
		sig, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key},
			(&jose.SignerOptions{}).WithType("JWT").WithHeader("kid", "test"))
		check(err)
		now := time.Now()
		std := jwt.Claims{Issuer: issuer, Audience: jwt.Audience{g.client}, Subject: fmt.Sprint(g.user["preferred_username"]),
			IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(5 * time.Minute))}
		id, err := jwt.Signed(sig).Claims(std).Claims(g.user).Claims(map[string]any{"nonce": g.nonce}).Serialize()
		check(err)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"access_token": "test", "token_type": "Bearer", "expires_in": 300, "id_token": id})
	})
}

func loadKey(p string) *rsa.PrivateKey {
	if b, err := os.ReadFile(p); err == nil {
		blk, _ := pem.Decode(b)
		k, err := x509.ParsePKCS1PrivateKey(blk.Bytes)
		check(err)
		return k
	}
	k, err := rsa.GenerateKey(rand.Reader, 2048)
	check(err)
	check(os.WriteFile(p, pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(k)}), 0o600))
	return k
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
