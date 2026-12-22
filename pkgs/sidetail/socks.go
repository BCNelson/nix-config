package main

import (
	"context"
	"fmt"
	"net"
	"strings"
	"time"

	"tailscale.com/net/socks5"
)

// socksListen is one --socks5 SLOT=ADDR.
type socksListen struct {
	slot string
	addr string
}

// parseSocksListen accepts SLOT=HOST:PORT with a loopback HOST. The proxy has
// no authentication -- Firefox, its main client, cannot send SOCKS5
// credentials -- so anything that can reach the port can dial into the
// tailnet as this node. Loopback keeps that to this machine; it is still open
// to every local user, unlike the daemon's 0600 unix socket.
func parseSocksListen(v string) (socksListen, error) {
	slot, addr, ok := strings.Cut(v, "=")
	if !ok {
		return socksListen{}, fmt.Errorf("--socks5 %q: want SLOT=HOST:PORT", v)
	}
	if err := validSlot(slot); err != nil {
		return socksListen{}, err
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return socksListen{}, fmt.Errorf("--socks5 %q: %v", v, err)
	}
	if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
		return socksListen{}, fmt.Errorf("--socks5 %q: the proxy has no authentication, so it only listens on loopback", v)
	}
	return socksListen{slot: slot, addr: addr}, nil
}

// listenSocks serves a SOCKS5 proxy into s.slot until ctx ends.
//
// What a connection reaches is tsnet's UserDial: MagicDNS names and tailnet
// addresses (plus any subnet routes the slot accepts) go over the slot's
// tailnet, and anything else is dialed from this machine's own network. The
// slot sets no exit node, so ordinary traffic sent here never crosses the
// tailnet. Names MagicDNS does not know are resolved by this machine's
// resolver, not the tailnet's split DNS.
//
// UDP ASSOCIATE is refused: node.dial is TCP only, and browsers do not send
// QUIC over SOCKS anyway.
func (d *daemon) listenSocks(ctx context.Context, s socksListen) (net.Listener, error) {
	ln, err := net.Listen("tcp", s.addr)
	if err != nil {
		return nil, fmt.Errorf("SOCKS5 proxy for slot %q: %w", s.slot, err)
	}
	srv := &socks5.Server{
		Logf: func(f string, a ...any) { d.logger.Printf("["+s.slot+" socks5] "+f, a...) },
		Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if network != "tcp" {
				return nil, fmt.Errorf("%s is not supported, only tcp", network)
			}
			return d.dialSlot(ctx, s.slot, addr)
		},
	}
	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()
	go func() {
		if err := srv.Serve(ln); err != nil && ctx.Err() == nil {
			d.logger.Printf("[%s socks5] stopped: %v", s.slot, err)
		}
	}()
	return ln, nil
}

// dialTimeout bounds one dial through a slot, after it is ready.
const dialTimeout = 20 * time.Second

// dialSlot dials addr through a slot that already has a login, waiting
// briefly for it to come up. Shared by the unix-socket "dial" op and SOCKS5.
func (d *daemon) dialSlot(ctx context.Context, slot, addr string) (net.Conn, error) {
	n, err := d.get(slot, "", false)
	if err != nil {
		return nil, err
	}
	if err := n.ready(ctx); err != nil {
		return nil, err
	}
	dctx, cancel := context.WithTimeout(ctx, dialTimeout)
	defer cancel()
	c, err := n.dial(dctx, addr)
	if err != nil {
		return nil, &codedError{codeDial, fmt.Sprintf("dial %s via slot %q: %v", addr, slot, err)}
	}
	return c, nil
}
