// Package gateway is famd's sign-in layer: visitors of tenant apps sign in
// with Authentik through famd, and famd tells Traefik, request by request,
// whether to let them through and who they are.
//
// The same signing key and Authentik login also serve the MCP server and the
// fam CLI (OAuth tokens famd issues) and Forgejo (JWTs famd signs for its
// Authorized Integrations).
package gateway

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	_ "crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

// Keys signs and verifies famd's tokens. The key lives in famd's state
// directory: created on first start, kept across restarts so sessions and
// tokens survive them. It is not an agenix secret on purpose -- nothing but
// famd needs it, and losing it only signs everyone out.
type Keys struct {
	Issuer string
	priv   *ecdsa.PrivateKey
	kid    string
	signer jose.Signer
}

func LoadKeys(path, issuer string) (*Keys, error) {
	var priv *ecdsa.PrivateKey
	if b, err := os.ReadFile(path); err == nil {
		blk, _ := pem.Decode(b)
		if blk == nil {
			return nil, fmt.Errorf("%s: not PEM", path)
		}
		k, err := x509.ParseECPrivateKey(blk.Bytes)
		if err != nil {
			return nil, err
		}
		priv = k
	} else if errors.Is(err, os.ErrNotExist) {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, err
		}
		der, err := x509.MarshalECPrivateKey(k)
		if err != nil {
			return nil, err
		}
		if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}), 0o600); err != nil {
			return nil, err
		}
		priv = k
	} else {
		return nil, err
	}
	jwk := jose.JSONWebKey{Key: &priv.PublicKey}
	tp, err := jwk.Thumbprint(crypto.SHA256)
	if err != nil {
		return nil, err
	}
	kid := base64.RawURLEncoding.EncodeToString(tp)
	sig, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.ES256, Key: priv},
		(&jose.SignerOptions{}).WithType("JWT").WithHeader("kid", kid))
	if err != nil {
		return nil, err
	}
	return &Keys{Issuer: issuer, priv: priv, kid: kid, signer: sig}, nil
}

// JWKS is the public half, served at /.well-known/jwks.json.
func (k *Keys) JWKS() []byte {
	b, _ := json.Marshal(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{
		Key: &k.priv.PublicKey, KeyID: k.kid, Algorithm: "ES256", Use: "sig",
	}}})
	return b
}

// Sign issues a token. typ separates the kinds famd issues (app sessions,
// login tickets, OAuth access tokens, Forgejo JWTs) so one can never be
// replayed as another.
func (k *Keys) Sign(typ, subject string, audience []string, ttl time.Duration, extra any) (string, error) {
	now := time.Now()
	std := jwt.Claims{
		Issuer: k.Issuer, Subject: subject, Audience: audience,
		IssuedAt: jwt.NewNumericDate(now), NotBefore: jwt.NewNumericDate(now.Add(-30 * time.Second)),
		Expiry: jwt.NewNumericDate(now.Add(ttl)),
	}
	b := jwt.Signed(k.signer).Claims(std).Claims(map[string]any{"typ": typ})
	if extra != nil {
		b = b.Claims(extra)
	}
	return b.Serialize()
}

// Verify checks a token famd issued: signature, issuer, typ, audience and
// time; out receives the extra claims.
func (k *Keys) Verify(raw, typ, audience string, out any) (*jwt.Claims, error) {
	tok, err := jwt.ParseSigned(raw, []jose.SignatureAlgorithm{jose.ES256})
	if err != nil {
		return nil, err
	}
	var std jwt.Claims
	var meta struct {
		Typ string `json:"typ"`
	}
	dst := []any{&std, &meta}
	if out != nil {
		dst = append(dst, out)
	}
	if err := tok.Claims(&k.priv.PublicKey, dst...); err != nil {
		return nil, err
	}
	if meta.Typ != typ {
		return nil, fmt.Errorf("token type %q, want %q", meta.Typ, typ)
	}
	if err := std.ValidateWithLeeway(jwt.Expected{Issuer: k.Issuer, AnyAudience: jwt.Audience{audience}, Time: time.Now()}, 30*time.Second); err != nil {
		return nil, err
	}
	return &std, nil
}
