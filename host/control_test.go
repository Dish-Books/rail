package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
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
		c.URL = rail.url()
		c.AccessClientID = "client.access"
		c.AccessClientSecret = "access-secret"
		c.CPUs = 6
	})
	os.WriteFile(sshHostKeyPath, []byte("ssh-ed25519 AAAAhostkey root@mac\n"), 0o644)
	env.h.st.Sandboxes["sbx_old"] = &Sandbox{ID: "sbx_old", User: User{Name: "rail799", UID: 799}}
	env.h.gone = []string{"sbx_gone"}
	serve(t, env)

	c := rail.accept(t)
	if c.header.Get("X-Rail-Host-Token") != "host-token" || c.header.Get("Cf-Access-Client-Secret") != "access-secret" ||
		c.header.Get("X-Rail-Host") != "dev" {
		t.Fatal(c.header)
	}
	hello := c.read(t)
	if hello["t"] != "hello" || hello["cpus"] != 6.0 || hello["memory_gb"] != 13.0 || hello["slots"] != 1.0 ||
		hello["ssh_host_key"] != "ssh-ed25519 AAAAhostkey root@mac" {
		t.Fatal(hello)
	}
	if sb := hello["sandboxes"].([]any); len(sb) != 1 || sb[0].(map[string]any)["state"] != "stopped" {
		t.Fatal(hello)
	}
	// Junk, short binary frames and frames for no channel are let be; a
	// second welcome too.
	c.c.Write(context.Background(), websocket.MessageBinary, []byte{1})
	c.c.Write(context.Background(), websocket.MessageBinary, make([]byte, 20))
	c.c.Write(context.Background(), websocket.MessageText, []byte("junk"))
	c.send(t, map[string]any{"t": "ack", "ch": 9, "stream": 0, "offset": 1})
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 1000})
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 1000})
	if m := c.read(t); m["t"] != "state" || m["sandbox"] != "sbx_gone" || m["state"] != "gone" {
		t.Fatal(m)
	}

	repo := filepath.Join(env.srv, "sbx_1", "repo")
	r := c.call(t, "c1", "create", map[string]any{"sandbox": "sbx_1", "path": repo, "project": "prj_1"})
	if r["ok"] != true || r["result"].(map[string]any)["user"] != "rail700" {
		t.Fatal(r)
	}
	// Rail starts no runner here any more.
	if r = c.call(t, "c2", "start", map[string]any{"sandbox": "sbx_1", "token": "tok"}); r["ok"] != false ||
		!strings.Contains(r["error"].(string), "unknown method") {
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
	// A reply over 1 MiB goes as an error instead.
	if r = c.call(t, "c7", "create", map[string]any{"sandbox": strings.Repeat("x", maxText)}); r["ok"] != false ||
		r["error"] != "the reply was over 1 MiB" {
		t.Fatal(r)
	}

	// A change of capacity is news.
	cfg := *env.h.cfg
	cfg.Slots = 2
	writeConfig(t, env.cfg, cfg)
	c.send(t, map[string]any{"t": "call", "id": "c8", "method": "create", "params": map[string]any{"sandbox": "sbx_1", "path": repo}})
	if m := c.readType(t, "capacity"); m["slots"] != 2.0 {
		t.Fatal(m)
	}
	if r = c.readType(t, "reply"); r["id"] != "c8" || r["ok"] != true {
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

func TestHelloWithoutHostKey(t *testing.T) {
	env := newTestHost(t, nil)
	if h := env.h.hello(context.Background()); h.SSHHostKey != "" {
		t.Fatal(h.SSHHostKey)
	}
	data, _ := json.Marshal(env.h.hello(context.Background()))
	if strings.Contains(string(data), "ssh_host_key") {
		t.Fatal(string(data))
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
