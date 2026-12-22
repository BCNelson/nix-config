package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestParseSocksListen(t *testing.T) {
	for _, v := range []string{"default=127.0.0.1:1055", "work=[::1]:1056", "default=localhost:1055"} {
		if _, err := parseSocksListen(v); err != nil {
			t.Errorf("%q: %v", v, err)
		}
	}
	for _, v := range []string{"127.0.0.1:1055", "default=0.0.0.0:1055", "default=:1055", "default=192.168.3.5:1055", "Bad=127.0.0.1:1"} {
		if _, err := parseSocksListen(v); err == nil {
			t.Errorf("%q: accepted", v)
		}
	}
}

// socksConnect speaks just enough SOCKS5 (no auth, CONNECT by domain name)
// to stand in for Firefox with remote DNS on.
func socksConnect(t *testing.T, proxy, host string, port uint16) (net.Conn, byte) {
	t.Helper()
	c, err := net.DialTimeout("tcp", proxy, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := c.Write([]byte{5, 1, 0}); err != nil {
		t.Fatal(err)
	}
	var greet [2]byte
	if _, err := io.ReadFull(c, greet[:]); err != nil || greet != [2]byte{5, 0} {
		t.Fatalf("greeting %v %v", greet, err)
	}
	req := append([]byte{5, 1, 0, 3, byte(len(host))}, host...)
	req = binary.BigEndian.AppendUint16(req, port)
	if _, err := c.Write(req); err != nil {
		t.Fatal(err)
	}
	var hdr [4]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		t.Fatal(err)
	}
	// Skip the bound address: IPv4, IPv6 or a length-prefixed name.
	skip := map[byte]int{1: 4, 4: 16}[hdr[3]]
	if hdr[3] == 3 {
		var n [1]byte
		_, _ = io.ReadFull(c, n[:])
		skip = int(n[0])
	}
	_, _ = io.ReadFull(c, make([]byte, skip+2))
	_ = c.SetDeadline(time.Time{})
	return c, hdr[1]
}

func TestSocksDialsThroughSlot(t *testing.T) {
	target := echoServer(t)
	var fn *fakeNode
	d, _ := startDaemon(t, func(slot, _, host string) (node, error) {
		fn = &fakeNode{slot: slot, hostname: host, target: target}
		return fn, nil
	})
	if err := runLogin("default", "", io.Discard); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ln, err := d.listenSocks(ctx, socksListen{slot: "default", addr: "127.0.0.1:0"})
	if err != nil {
		t.Fatal(err)
	}

	c, code := socksConnect(t, ln.Addr().String(), "romeo.b.nel.family", 443)
	defer c.Close()
	if code != 0 {
		t.Fatalf("reply code %d", code)
	}
	if _, err := c.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	_ = c.(*net.TCPConn).CloseWrite()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, _ := io.ReadAll(c)
	if string(got) != "HELLO" {
		t.Errorf("got %q", got)
	}
	// The name reaches the node unresolved, so MagicDNS can answer it.
	if len(fn.dialed) != 1 || fn.dialed[0] != "romeo.b.nel.family:443" {
		t.Errorf("dialed %v", fn.dialed)
	}
}

func TestSocksUnknownSlotFails(t *testing.T) {
	d, _ := startDaemon(t, func(string, string, string) (node, error) { return &fakeNode{}, nil })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ln, err := d.listenSocks(ctx, socksListen{slot: "nobody", addr: "127.0.0.1:0"})
	if err != nil {
		t.Fatal(err)
	}
	c, code := socksConnect(t, ln.Addr().String(), "romeo", 80)
	c.Close()
	if code == 0 {
		t.Error("a slot with no login proxied a connection")
	}
	if _, err := os.Stat(d.slotDir("nobody")); err == nil {
		t.Error("a SOCKS connection created slot state")
	}
}

func TestMigrateLegacyState(t *testing.T) {
	root := t.TempDir()
	legacy, base := filepath.Join(root, "hc-tailscale"), filepath.Join(root, "sidetail")
	for _, s := range []string{"default", "work", "kept"} {
		if err := os.MkdirAll(filepath.Join(legacy, s), 0o700); err != nil {
			t.Fatal(err)
		}
		_ = os.WriteFile(filepath.Join(legacy, s, "tailscaled.state"), []byte(s), 0o600)
	}
	_ = os.WriteFile(filepath.Join(legacy, "work", "hostname"), []byte("laptop-work\n"), 0o600)
	// A slot that already exists under the new name is not overwritten.
	_ = os.MkdirAll(filepath.Join(base, "kept"), 0o700)

	migrateLegacyState(base, log.New(io.Discard, "", 0))

	d := newDaemon(base, log.New(io.Discard, "", 0))
	if got := d.hostnameFor("default"); !strings.HasSuffix(got, "-hc") {
		t.Errorf("default hostname %q, want the old -hc name", got)
	}
	if got := d.hostnameFor("work"); got != "laptop-work" {
		t.Errorf("work hostname %q", got)
	}
	if b, _ := os.ReadFile(filepath.Join(base, "default", "tailscaled.state")); !bytes.Equal(b, []byte("default")) {
		t.Errorf("default state not moved: %q", b)
	}
	if _, err := os.Stat(filepath.Join(legacy, "kept", "tailscaled.state")); err != nil {
		t.Errorf("conflicting slot should stay behind: %v", err)
	}
	if _, err := os.Stat(filepath.Join(base, "kept", "tailscaled.state")); err == nil {
		t.Error("conflicting slot was overwritten")
	}
}
