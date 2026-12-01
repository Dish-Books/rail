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

// fakeRail is Rail as rail-host sees it: the control socket, and the archive
// and SSH CA rail-host fetches.
type fakeRail struct {
	t     *testing.T
	srv   *httptest.Server
	conns chan *railConn

	mu      sync.Mutex
	headers []http.Header
	// Answers the control socket with this status instead, when set.
	refuse  int
	archive http.HandlerFunc
	// Answers 404 when nil.
	sshCA http.HandlerFunc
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
		// A binary frame is up to 64 KiB past its header.
		c.SetReadLimit(1 << 21)
		rc := &railConn{c: c, header: req.Header, done: make(chan struct{})}
		r.conns <- rc
		select {
		case <-rc.done:
		case <-req.Context().Done():
		}
		c.CloseNow()
	})
	mux.HandleFunc("/sandbox/socket/host/archive", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		h := r.archive
		r.headers = append(r.headers, req.Header.Clone())
		r.mu.Unlock()
		h(w, req)
	})
	mux.HandleFunc("/sandbox/socket/host/ssh-ca", func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		h := r.sshCA
		r.headers = append(r.headers, req.Header.Clone())
		r.mu.Unlock()
		if h == nil {
			h = http.NotFound
		}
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

// read reads the next text frame, skipping binary ones.
func (c *railConn) read(t *testing.T) map[string]any {
	t.Helper()
	for {
		typ, data := c.next(t)
		if typ == websocket.MessageText {
			var m map[string]any
			json.Unmarshal(data, &m)
			return m
		}
	}
}

// next reads the next frame.
func (c *railConn) next(t *testing.T) (websocket.MessageType, []byte) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	typ, data, err := c.c.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	return typ, data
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
