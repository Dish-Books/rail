package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// fakeRail is Rail as rail-host sees it: the control socket, the sandbox
// socket the relay reaches, and the archive and runner rail-host fetches.
type fakeRail struct {
	t     *testing.T
	srv   *httptest.Server
	conns chan *railConn

	mu      sync.Mutex
	headers []http.Header
	// Answers the control socket with this status instead, when set.
	refuse  int
	archive http.HandlerFunc
	runner  http.HandlerFunc
}

type railConn struct {
	c      *websocket.Conn
	header http.Header
	done   chan struct{}
}

func newFakeRail(t *testing.T, tls bool) *fakeRail {
	r := &fakeRail{t: t, conns: make(chan *railConn, 4)}
	mux := http.NewServeMux()
	mux.HandleFunc("/sandbox/socket/host", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		refuse := r.refuse
		r.mu.Unlock()
		if refuse != 0 {
			w.WriteHeader(refuse)
			return
		}
		c, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		rc := &railConn{c: c, header: req.Header, done: make(chan struct{})}
		r.conns <- rc
		select {
		case <-rc.done:
		case <-req.Context().Done():
		}
		c.CloseNow()
	})
	// The sandbox socket echoes, after saying what it was asked with.
	mux.HandleFunc("/sandbox/socket", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		r.headers = append(r.headers, req.Header.Clone())
		r.mu.Unlock()
		c, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		defer c.CloseNow()
		hdr, _ := json.Marshal(map[string]any{"path": req.URL.Path, "query": req.URL.RawQuery, "host": req.Host})
		c.Write(req.Context(), websocket.MessageText, hdr)
		for {
			typ, data, err := c.Read(req.Context())
			if err != nil {
				return
			}
			c.Write(req.Context(), typ, data)
		}
	})
	mux.HandleFunc("/sandbox/socket/host/archive", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		h := r.archive
		r.headers = append(r.headers, req.Header.Clone())
		r.mu.Unlock()
		h(w, req)
	})
	mux.HandleFunc("/sandbox/socket/host/runner", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		h := r.runner
		r.headers = append(r.headers, req.Header.Clone())
		r.mu.Unlock()
		h(w, req)
	})
	if tls {
		r.srv = httptest.NewTLSServer(mux)
	} else {
		r.srv = httptest.NewServer(mux)
	}
	t.Cleanup(r.srv.Close)
	return r
}

// url is the sandbox socket's, for a config.
func (r *fakeRail) url() string {
	return "ws" + strings.TrimPrefix(r.srv.URL, "http") + "/sandbox/socket"
}

func (r *fakeRail) lastHeader() http.Header {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.headers[len(r.headers)-1]
}

func (r *fakeRail) accept(t *testing.T) *railConn {
	t.Helper()
	select {
	case c := <-r.conns:
		return c
	case <-time.After(5 * time.Second):
		t.Fatal("rail-host never connected")
		return nil
	}
}

func (c *railConn) read(t *testing.T) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, data, err := c.c.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	json.Unmarshal(data, &m)
	return m
}

// readType reads until a message of type t, skipping others.
func (c *railConn) readType(t *testing.T, typ string) map[string]any {
	t.Helper()
	for {
		if m := c.read(t); m["t"] == typ {
			return m
		}
	}
}

func (c *railConn) send(t *testing.T, v any) {
	t.Helper()
	data, _ := json.Marshal(v)
	if err := c.c.Write(context.Background(), websocket.MessageText, data); err != nil {
		t.Fatal(err)
	}
}

// call makes a call and returns its reply.
func (c *railConn) call(t *testing.T, id, method string, params any) map[string]any {
	t.Helper()
	c.send(t, map[string]any{"t": "call", "id": id, "method": method, "params": params})
	for {
		m := c.readType(t, "reply")
		if m["id"] == id {
			return m
		}
	}
}
