package main

import (
	"bufio"
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// dialRelay connects to a relay socket as a runner would, asking for path.
func dialRelay(t *testing.T, sock, path string, hdr http.Header) (*websocket.Conn, error) {
	t.Helper()
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", sock)
	}}}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, "ws://rail.dishbooks.com"+path, &websocket.DialOptions{HTTPClient: client, HTTPHeader: hdr})
	return c, err
}

func relayHost(t *testing.T, rail *fakeRail) (*testEnv, *relay) {
	env := newTestHost(t, func(c *Config) {
		c.URL = rail.url()
		c.AccessClientID = "client.access"
		c.AccessClientSecret = "access-secret"
	})
	rl, err := env.h.listenRelay(&Sandbox{ID: "sbx_1", User: User{Name: "rail700", UID: 700}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(rl.close)
	return env, rl
}

func TestRelay(t *testing.T) {
	for _, tls := range []bool{false, true} {
		rail := newFakeRail(t, tls)
		if tls {
			pool := x509.NewCertPool()
			pool.AddCert(rail.srv.Certificate())
			setVar(t, &railRoots, pool)
		}
		env, rl := relayHost(t, rail)
		if !strings.Contains(strings.Join(env.owns, " "), rl.path+" 700:20") {
			t.Fatal(env.owns)
		}
		hdr := http.Header{}
		hdr.Set("X-Rail-Sandbox-Token", "sandbox-token")
		hdr.Set("X-Rail-Host-Token", "spoofed")
		hdr.Set("Cf-Access-Client-Secret", "spoofed")
		hdr.Set("X-Forwarded-For", "1.2.3.4")
		c, err := dialRelay(t, rl.path, "/sandbox/socket/host?x=1", hdr)
		if err != nil {
			t.Fatal(err)
		}
		ctx := context.Background()
		_, first, err := c.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		var seen map[string]string
		json.Unmarshal(first, &seen)
		up, _ := url.Parse(rail.url())
		// Whatever the runner asks for, it reaches the sandbox socket only.
		if seen["path"] != "/sandbox/socket" || seen["query"] != "" || seen["host"] != up.Host {
			t.Fatal(seen)
		}
		got := rail.lastHeader()
		if got.Get("X-Rail-Host-Token") != "host-token" || got.Get("Cf-Access-Client-Id") != "client.access" ||
			got.Get("Cf-Access-Client-Secret") != "access-secret" || got.Get("X-Rail-Sandbox-Token") != "sandbox-token" ||
			got.Get("X-Forwarded-For") != "" {
			t.Fatal(got)
		}
		for _, typ := range []websocket.MessageType{websocket.MessageText, websocket.MessageBinary} {
			c.Write(ctx, typ, []byte("hello"))
			gotTyp, echo, err := c.Read(ctx)
			if err != nil || gotTyp != typ || string(echo) != "hello" {
				t.Fatal(gotTyp, string(echo), err)
			}
		}
		c.Close(websocket.StatusNormalClosure, "")
	}
}

func TestRelayRefuses(t *testing.T) {
	rail := newFakeRail(t, false)
	env, rl := relayHost(t, rail)

	// Not an upgrade.
	conn, err := net.Dial("unix", rl.path)
	if err != nil {
		t.Fatal(err)
	}
	io.WriteString(conn, "GET /sandbox/socket HTTP/1.1\r\nHost: x\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil || resp.StatusCode != 400 {
		t.Fatal(resp, err)
	}
	conn.Close()

	// Not HTTP at all.
	conn, _ = net.Dial("unix", rl.path)
	io.WriteString(conn, "\x00\x01junk\r\n\r\n")
	if _, err := io.ReadAll(conn); err != nil {
		t.Fatal(err)
	}
	conn.Close()

	// Rail can't be reached.
	cfg := *env.h.cfg
	cfg.URL = "ws://127.0.0.1:1/sandbox/socket"
	env.h.cfg = &cfg
	if _, err := dialRelay(t, rl.path, "/sandbox/socket", nil); err == nil || !strings.Contains(err.Error(), "502") {
		t.Fatal(err)
	}
	if !strings.Contains(env.log.String(), "relay:") {
		t.Fatal(env.log.String())
	}
}

func TestRelayListenFails(t *testing.T) {
	env := newTestHost(t, nil)
	setVar(t, &lchown, func(string, int, int) error { return errors.New("lchown failed") })
	if _, err := env.h.listenRelay(&Sandbox{ID: "sbx_1"}); err == nil {
		t.Fatal("served a socket it couldn't give the user")
	}
}

func TestDialRailDefaultPorts(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	for _, u := range []string{"ws://127.0.0.1/sandbox/socket", "wss://127.0.0.1/sandbox/socket"} {
		parsed, _ := url.Parse(u)
		if c, err := dialRail(ctx, parsed); err == nil {
			c.Close()
		}
	}
}

func TestHeaderHas(t *testing.T) {
	hdr := http.Header{"Connection": {"keep-alive, Upgrade"}}
	if !headerHas(hdr, "Connection", "upgrade") || headerHas(hdr, "Connection", "close") || headerHas(hdr, "Upgrade", "websocket") {
		t.Fatal(hdr)
	}
}
