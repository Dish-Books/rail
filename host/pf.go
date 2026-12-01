package main

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

const pfAnchor = "com.apple/rail"

func pfRules(uidMin, uidMax int) string {
	return fmt.Sprintf(`# rail-host: sandbox users (UIDs %d to %d) reach the internet, never the local network.
table <rail_local> const { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4, fc00::/7, fe80::/10, ff00::/8 }
block return out quick proto { tcp, udp } from any to <rail_local> user %d >< %d
`, uidMin, uidMax, uidMin-1, uidMax+1)
}

var isolateRetry = 30 * time.Second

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
