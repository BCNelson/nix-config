// sidetail puts this machine on tailnets its own tailscaled is not on -- a
// work laptop whose system Tailscale belongs to the work tailnet, say --
// without touching the system tailscaled, its routes or its DNS. A user
// daemon keeps one embedded userspace tsnet node per "slot" (one slot per
// tailnet login) and offers two ways through it:
//
//   - `sidetail ssh`, a Tailscale SSH client and herdr-core's --via transport:
//     hc machine add --via 'sidetail ssh bcnelson@romeo' --name romeo
//   - a SOCKS5 proxy per slot (serve --socks5 SLOT=ADDR), for a browser
//     profile or anything else that can use one.
//
// It started as hc-tailscale, herdr-core only; that name is kept as an alias
// so existing --via entries keep working.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
)

const usage = `sidetail: reach a second tailnet from a userspace node, beside the system Tailscale

Usage:
  sidetail serve [--socks5 SLOT=ADDR]...           run the daemon (systemd user service)
  sidetail [--slot S] login [--hostname H]         sign slot S into a tailnet
  sidetail [--slot S] status                       show slot S (slots: every slot)
  sidetail slots                                   show every slot
  sidetail [--slot S] logout                       sign slot S out
  sidetail [--slot S] ssh [user@]host[:port] CMD   run CMD there over Tailscale SSH

A slot is one tsnet node with its own login, so it can join its own tailnet;
the default slot is "default". One slot reaches every machine on its tailnet:

  hc machine add --via 'sidetail ssh bcnelson@romeo' --name romeo
  hc machine add --via 'sidetail --slot work ssh me@devbox' --name devbox

--socks5 default=127.0.0.1:1055 serves a SOCKS5 proxy into slot "default" on
that loopback address. Tailnet addresses and MagicDNS names go over the slot's
tailnet; anything else is dialed from this machine's own network.
`

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(argv []string) int {
	fs := flag.NewFlagSet("sidetail", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(os.Stderr, usage) }
	slot := fs.String("slot", envOr(defaultSlot, "SIDETAIL_SLOT", "HC_TAILSCALE_SLOT"), "slot (tsnet node) to use")
	if err := fs.Parse(argv); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	args := fs.Args()
	if len(args) == 0 {
		fmt.Fprint(os.Stderr, usage)
		return 2
	}
	if err := validSlot(*slot); err != nil {
		fmt.Fprintln(os.Stderr, "sidetail:", err)
		return 2
	}

	var err error
	switch args[0] {
	case "serve":
		sf := flag.NewFlagSet("serve", flag.ContinueOnError)
		var socks []socksListen
		sf.Func("socks5", "SLOT=ADDR: serve a SOCKS5 proxy into SLOT on loopback ADDR (repeatable)", func(v string) error {
			s, err := parseSocksListen(v)
			if err == nil {
				socks = append(socks, s)
			}
			return err
		})
		if sf.Parse(args[1:]) != nil {
			return 2
		}
		err = serve(socks)
	case "login":
		lf := flag.NewFlagSet("login", flag.ContinueOnError)
		hostname := lf.String("hostname", "", "device name for a new slot (default <machine>-sidetail[-<slot>])")
		if lf.Parse(args[1:]) != nil {
			return 2
		}
		err = runLogin(*slot, *hostname, os.Stdout)
	case "status":
		err = runSimple("status", *slot, os.Stdout)
	case "slots":
		err = runSimple("status", "", os.Stdout)
	case "logout":
		err = runSimple("logout", *slot, os.Stdout)
	case "ssh":
		if len(args) < 2 {
			fmt.Fprint(os.Stderr, usage)
			return 2
		}
		err = runSSH(*slot, args[1], args[2:])
	case "help", "-h", "--help":
		fmt.Fprint(os.Stdout, usage)
		return 0
	default:
		fmt.Fprintf(os.Stderr, "sidetail: unknown command %q\n\n%s", args[0], usage)
		return 2
	}

	if err == nil {
		return 0
	}
	var ee *exitError
	if errors.As(err, &ee) {
		if ee.msg != "" {
			fmt.Fprintln(os.Stderr, "sidetail:", ee.msg)
		}
		return ee.code
	}
	fmt.Fprintln(os.Stderr, "sidetail:", err)
	return 1
}

// envOr returns the first of keys that is set, else def. Each setting is read
// under its sidetail name first and its old hc-tailscale name second.
func envOr(def string, keys ...string) string {
	for _, k := range keys {
		if v := os.Getenv(k); v != "" {
			return v
		}
	}
	return def
}

func serve(socks []socksListen) error {
	base, err := stateBase()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(base, 0o700); err != nil {
		return err
	}
	logger := log.New(os.Stderr, "", 0)
	// Before any slot starts: a node booting from an empty dir would register
	// a fresh device instead of the one already logged in.
	migrateLegacyState(base, logger)

	path, err := socketPath()
	if err != nil {
		return err
	}
	ln, err := listen(path)
	if err != nil {
		return err
	}
	defer os.Remove(path)

	d := newDaemon(base, logger)
	defer d.closeAll()
	d.startKnown()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	for _, s := range socks {
		sln, err := d.listenSocks(ctx, s)
		if err != nil {
			return err
		}
		logger.Printf("[%s] SOCKS5 proxy on %s", s.slot, sln.Addr())
	}
	logger.Printf("listening on %s, state in %s", path, base)
	return d.serve(ctx, ln)
}
