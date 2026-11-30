package main

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestPFRules(t *testing.T) {
	r := pfRules(700, 799)
	for _, want := range []string{"user 699 >< 800", "192.168.0.0/16", "169.254.0.0/16", "fe80::/10", "block return out quick"} {
		if !strings.Contains(r, want) {
			t.Fatalf("no %q in\n%s", want, r)
		}
	}
}

func TestLoadPF(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	if err := env.h.loadPF(ctx); err != nil {
		t.Fatal(err)
	}
	if len(env.sys.ran("/etc/pf.conf")) != 0 || len(env.sys.ran("pfctl -a com.apple/rail -f -")) != 1 || len(env.sys.ran("pfctl -E")) != 1 {
		t.Fatal(env.sys.calls)
	}

	// The main ruleset doesn't evaluate Apple's anchors: it is loaded again.
	env.sys.setOutput("pfctl -s rules", "")
	if err := env.h.loadPF(ctx); err != nil || len(env.sys.ran("pfctl -f /etc/pf.conf")) != 1 {
		t.Fatal(err)
	}

	for _, step := range []string{"pfctl -s rules", "pfctl -f /etc/pf.conf", "-f -", "pfctl -E", "com.apple/rail -s rules"} {
		env.sys.fails = map[string]error{}
		env.sys.fail(step)
		if err := env.h.loadPF(ctx); err == nil {
			t.Fatalf("loaded with %s failing", step)
		}
	}
	env.sys.fails = map[string]error{}
	env.sys.outputs = map[string]string{"com.apple/rail -s rules": "nothing"}
	if err := env.h.loadPF(ctx); err == nil || !strings.Contains(err.Error(), "isn't there") {
		t.Fatal(err)
	}
}

func TestIsolate(t *testing.T) {
	env := newTestHost(t, nil)
	env.h.isolated = false
	env.sys.fail("pfctl -E")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		env.h.isolate(ctx)
		close(done)
	}()
	eventually(t, "a retry", func() bool { return len(env.sys.ran("pfctl -E")) > 2 })
	env.sys.mu.Lock()
	env.sys.fails = map[string]error{}
	env.sys.mu.Unlock()
	<-done
	env.h.mu.Lock()
	isolated, ready := env.h.isolated, env.h.st.Ready
	env.h.mu.Unlock()
	if !isolated || ready == nil || !strings.Contains(env.log.String(), "loading the pf anchor") {
		t.Fatal(isolated, ready, env.log.String())
	}

	// It gives up when rail-host stops.
	env.sys.fail("pfctl -E")
	setVar(t, &isolateRetry, time.Hour)
	cancel()
	env.h.isolate(ctx)
}
