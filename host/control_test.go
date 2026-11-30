package main

import (
	"context"
	"errors"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// serve runs rail-host's control loop against rail until the test ends.
func serve(t *testing.T, env *testEnv) context.CancelFunc {
	ctx, cancel := context.WithCancel(context.Background())
	env.h.ctx = ctx
	done := make(chan struct{})
	go func() {
		env.h.controlLoop(ctx)
		close(done)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return cancel
}

func TestControlSocket(t *testing.T) {
	rail := newFakeRail(t, false)
	env := newTestHost(t, func(c *Config) {
		withRunner(c)
		c.URL = rail.url()
		c.AccessClientID = "client.access"
		c.AccessClientSecret = "access-secret"
		c.CPUs = 6
	})
	env.h.st.Sandboxes["sbx_old"] = &Sandbox{ID: "sbx_old", User: User{Name: "rail799", UID: 799}}
	env.h.gone = []string{"sbx_gone"}
	serve(t, env)

	c := rail.accept(t)
	if c.header.Get("X-Rail-Host-Token") != "host-token" || c.header.Get("Cf-Access-Client-Secret") != "access-secret" ||
		c.header.Get("X-Rail-Host") != "dev" {
		t.Fatal(c.header)
	}
	hello := c.read(t)
	if hello["t"] != "hello" || hello["cpus"] != 6.0 || hello["memory_gb"] != 13.0 || hello["slots"] != 1.0 {
		t.Fatal(hello)
	}
	if sb := hello["sandboxes"].([]any); len(sb) != 1 || sb[0].(map[string]any)["state"] != "stopped" {
		t.Fatal(hello)
	}
	// Junk and binary frames are let be; a second welcome too.
	c.c.Write(context.Background(), websocket.MessageBinary, []byte{1})
	c.c.Write(context.Background(), websocket.MessageText, []byte("junk"))
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 5})
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 5})
	if m := c.read(t); m["t"] != "state" || m["sandbox"] != "sbx_gone" || m["state"] != "gone" {
		t.Fatal(m)
	}

	repo := filepath.Join(env.srv, "sbx_1", "repo")
	r := c.call(t, "c1", "create", map[string]any{"sandbox": "sbx_1", "path": repo, "project": "prj_1"})
	if r["ok"] != true || r["result"].(map[string]any)["user"] != "rail700" {
		t.Fatal(r)
	}
	r = c.call(t, "c2", "start", map[string]any{"sandbox": "sbx_1", "token": "tok", "env": map[string]string{}})
	if r["ok"] != true || r["result"].(map[string]any)["pid"] == nil {
		t.Fatal(r)
	}
	if r = c.call(t, "c3", "launch", map[string]any{}); r["ok"] != false || !strings.Contains(r["error"].(string), "unknown method") {
		t.Fatal(r)
	}
	if r = c.call(t, "c4", "create", "not an object"); r["ok"] != false || !strings.Contains(r["error"].(string), "bad params") {
		t.Fatal(r)
	}
	if r = c.call(t, "c5", "cache", map[string]any{"project": "prj_1", "commit": commit, "command": "x"}); r["ok"] != true {
		t.Fatal(r)
	}
	if r = c.call(t, "c6", "stop", map[string]any{"sandbox": "nope"}); r["ok"] != true {
		t.Fatal(r)
	}

	// The runner exits on its own: Rail hears.
	env.sys.proc(0).exit(errors.New("exit status 2"))
	if m := c.readType(t, "state"); m["sandbox"] != "sbx_1" || m["state"] != "stopped" || !strings.Contains(m["reason"].(string), "exit status 2") {
		t.Fatal(m)
	}
	// So does a change of capacity.
	cfg := *env.h.cfg
	cfg.Slots = 2
	writeConfig(t, env.cfg, cfg)
	c.send(t, map[string]any{"t": "call", "id": "c7", "method": "start", "params": map[string]any{"sandbox": "sbx_1", "token": "tok"}})
	if m := c.readType(t, "capacity"); m["slots"] != 2.0 {
		t.Fatal(m)
	}
	if r = c.readType(t, "reply"); r["id"] != "c7" || r["ok"] != true {
		t.Fatal(r)
	}

	// Rail drops it: it comes back with a new hello.
	close(c.done)
	c = rail.accept(t)
	if m := c.read(t); m["t"] != "hello" {
		t.Fatal(m)
	}
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1"})
	if r = c.call(t, "c1", "delete", map[string]any{"sandbox": "sbx_old"}); r["ok"] != true {
		t.Fatal(r)
	}
}

func TestControlSocketRefused(t *testing.T) {
	rail := newFakeRail(t, false)
	rail.refuse = http.StatusForbidden
	env := newTestHost(t, func(c *Config) { c.URL = rail.url() })
	serve(t, env)
	eventually(t, "a refusal", func() bool { return strings.Contains(env.log.String(), "check host_token") })
}

func TestControlSocketPingUnanswered(t *testing.T) {
	rail := newFakeRail(t, false)
	env := newTestHost(t, func(c *Config) { c.URL = rail.url() })
	serve(t, env)
	c := rail.accept(t)
	c.read(t)
	// Rail stops reading, so pings go unanswered and rail-host drops it.
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 1})
	next := rail.accept(t)
	close(c.done)
	close(next.done)
}

func TestControlSocketDefaultPing(t *testing.T) {
	rail := newFakeRail(t, false)
	env := newTestHost(t, func(c *Config) { c.URL = rail.url() })
	cancel := serve(t, env)
	c := rail.accept(t)
	c.read(t)
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1"})
	if r := c.call(t, "c1", "stop", map[string]any{"sandbox": "x"}); r["ok"] != true {
		t.Fatal(r)
	}
	cancel()
}

func TestMemoryGB(t *testing.T) {
	env := newTestHost(t, nil)
	ctx := context.Background()
	if got := env.h.memoryGB(ctx, &Config{MemoryGB: 9}); *got != 9 {
		t.Fatal(*got)
	}
	env.sys.setOutput("hw.memsize", "2147483648\n")
	if got := env.h.memoryGB(ctx, &Config{}); *got != 1 {
		t.Fatal(*got)
	}
	env.sys.setOutput("hw.memsize", "lots\n")
	if env.h.memoryGB(ctx, &Config{}) != nil {
		t.Fatal("parsed junk")
	}
	env.sys.fail("hw.memsize")
	if env.h.memoryGB(ctx, &Config{}) != nil {
		t.Fatal("made up a figure")
	}
}

func TestEmitWithoutRail(t *testing.T) {
	env := newTestHost(t, nil)
	env.h.emit(stateMsg{T: "state"})
	time.Sleep(time.Millisecond)
}
