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
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"net/http"
	"os"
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
	_ = fs.Parse(os.Args[2:])
	key := loadKey(*keyPath)

	switch os.Args[1] {
	case "serve":
		jwks := jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: &key.PublicKey, KeyID: "test", Algorithm: "RS256", Use: "sig"}}}
		http.HandleFunc("/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"issuer": *issuer, "jwks_uri": *issuer + "/jwks",
				"id_token_signing_alg_values_supported": []string{"RS256"},
			})
		})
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
