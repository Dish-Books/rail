package main

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

// pfAnchor sits under Apple's own anchor, which macOS's /etc/pf.conf
// evaluates (anchor "com.apple/*"), so rail-host changes no file of macOS's.
const pfAnchor = "com.apple/rail"

// pfRules keeps sandbox users, by UID, off every local, link-local and
// private network, and lets them reach the internet. pf can tell a socket's
// user only for TCP and UDP; "><" is a range without its ends. Names resolve
// through mDNSResponder, which is not a sandbox user, so DNS still works.
func pfRules(uidMin, uidMax int) string {
	return fmt.Sprintf(`# rail-host: sandbox users (UIDs %d to %d) reach the internet, never the local network.
table <rail_local> const { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4, fc00::/7, fe80::/10, ff00::/8 }
block return out quick proto { tcp, udp } from any to <rail_local> user %d >< %d
`, uidMin, uidMax, uidMin-1, uidMax+1)
}

// How long isolate waits before trying pf again.
var isolateRetry = 30 * time.Second

// isolate loads the pf anchor, trying until it can, and only then lets
// rail-host make sandbox users.
func (h *Host) isolate(ctx context.Context) {
	for {
		err := h.loadPF(ctx)
		if err == nil {
			h.mu.Lock()
			h.isolated = true
			h.mu.Unlock()
			h.logf("pf anchor %s loaded", pfAnchor)
			h.fillPool(ctx)
			h.wake()
			return
		}
		h.logf("loading the pf anchor: %v", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(isolateRetry):
		}
	}
}

func (h *Host) loadPF(ctx context.Context) error {
	cfg := h.config()
	pf := func(stdin string, args ...string) (string, error) {
		c := Cmd{Argv: append([]string{"pfctl"}, args...)}
		if stdin != "" {
			c.Stdin = strings.NewReader(stdin)
		}
		out, err := h.sys.Run(ctx, c)
		return string(out), err
	}
	// The main ruleset must evaluate Apple's anchors; macOS loads it at boot,
	// but it may have been flushed.
	main, err := pf("", "-s", "rules")
	if err != nil {
		return err
	}
	if !strings.Contains(main, `anchor "com.apple/*"`) {
		if _, err := pf("", "-f", "/etc/pf.conf"); err != nil {
			return err
		}
	}
	if _, err := pf(pfRules(cfg.UIDMin, cfg.UIDMax), "-a", pfAnchor, "-f", "-"); err != nil {
		return err
	}
	// Takes a reference on pf being enabled, which stays after pfctl exits.
	if _, err := pf("", "-E"); err != nil {
		return err
	}
	rules, err := pf("", "-a", pfAnchor, "-s", "rules")
	if err != nil {
		return err
	}
	if !strings.Contains(rules, "block return out quick") {
		return errors.New("the anchor's rule isn't there after loading it")
	}
	return nil
}
