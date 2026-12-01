package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// sshd is a TCP server standing in for sshd: it echoes what it reads until
// its peer's eof, then closes, or closes at once while hangUp is set, and says
// when each connection is over.
type sshd struct {
	addr   string
	over   chan struct{}
	hangUp atomic.Bool
}

// newSSHD starts the test's sshd, before any host, which dials it from then
// on.
func newSSHD(t *testing.T) *sshd {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	s := &sshd{addr: ln.Addr().String(), over: make(chan struct{}, 16)}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				if !s.hangUp.Load() {
					io.Copy(c, c)
				}
				c.Close()
				s.over <- struct{}{}
			}()
		}
	}()
	setVar(t, &sshAddr, s.addr)
	return s
}

func (s *sshd) waitOver(t *testing.T) {
	t.Helper()
	select {
	case <-s.over:
	case <-time.After(5 * time.Second):
		t.Fatal("the connection to sshd stayed open")
	}
}

// setDial stands in for the host's dial to sshd.
func (e *testEnv) setDial(dial func(context.Context) (net.Conn, error)) {
	e.h.mu.Lock()
	defer e.h.mu.Unlock()
	e.h.dial = dial
}

// tcpHost is a host connected to Rail and welcomed, with sandbox sbx_1.
func tcpHost(t *testing.T) (*testEnv, *railConn) {
	t.Helper()
	rail := newFakeRail(t, false)
	env := newTestHost(t, func(c *Config) { c.URL = rail.url() })
	env.create(t, "sbx_1")
	env.h.bg.Wait()
	serve(t, env)
	c := rail.accept(t)
	c.read(t)
	c.send(t, map[string]any{"t": "welcome", "host": "hst_1", "ping_ms": 60000})
	return env, c
}

func frame(ch uint32, stream byte, off uint64, p []byte) []byte {
	b := make([]byte, frameHeader, frameHeader+len(p))
	binary.BigEndian.PutUint32(b, ch)
	b[4] = stream
	binary.BigEndian.PutUint64(b[5:], off)
	return append(b, p...)
}

func (c *railConn) sendFrame(t *testing.T, ch uint32, stream byte, off uint64, p []byte) {
	t.Helper()
	if err := c.c.Write(context.Background(), websocket.MessageBinary, frame(ch, stream, off, p)); err != nil {
		t.Fatal(err)
	}
}

func (c *railConn) open(t *testing.T, ch uint32) {
	t.Helper()
	c.send(t, map[string]any{"t": "open", "ch": ch, "kind": "tcp", "sandbox": "sbx_1"})
}

// readChannel reads frames until one about ch: its bytes, or a text message.
func (c *railConn) readChannel(t *testing.T, ch uint32) (data []byte, msg map[string]any) {
	t.Helper()
	for {
		typ, b := c.next(t)
		if typ == websocket.MessageBinary {
			if binary.BigEndian.Uint32(b) == ch {
				return b, nil
			}
			continue
		}
		if m := decode(b); m["ch"] == float64(ch) {
			return nil, m
		}
	}
}

func decode(b []byte) map[string]any {
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	return m
}

func (e *testEnv) channels() int {
	e.h.mu.Lock()
	defer e.h.mu.Unlock()
	return len(e.h.chans)
}

func TestTCPChannel(t *testing.T) {
	sshd := newSSHD(t)
	env, c := tcpHost(t)
	// A grant that ended; a connection lends the Mac to it again.
	env.h.stop(context.Background(), stopParams{Sandbox: "sbx_1"})
	c.open(t, 1)
	c.sendFrame(t, 1, 0, 0, []byte("SSH-2.0-OpenSSH"))
	data, _ := c.readChannel(t, 1)
	if binary.BigEndian.Uint64(data[5:]) != 0 || data[4] != 0 || string(data[frameHeader:]) != "SSH-2.0-OpenSSH" {
		t.Fatalf("%q", data)
	}
	env.h.mu.Lock()
	active := env.h.st.Sandboxes["sbx_1"].Active
	env.h.mu.Unlock()
	if !active {
		t.Fatal("the sandbox isn't active")
	}
	// Rail's eof reaches sshd, which closes; its eof comes back, then the
	// close, with no error.
	c.send(t, map[string]any{"t": "eof", "ch": 1, "stream": 0})
	if _, m := c.readChannel(t, 1); m["t"] != "eof" || m["stream"] != 0.0 {
		t.Fatal(m)
	}
	if _, m := c.readChannel(t, 1); m["t"] != "close" || m["error"] != nil {
		t.Fatal(m)
	}
	sshd.waitOver(t)
	eventually(t, "the channel to go", func() bool { return env.channels() == 0 })

	// sshd ends first, then Rail.
	sshd.hangUp.Store(true)
	c.open(t, 3)
	if _, m := c.readChannel(t, 3); m["t"] != "eof" {
		t.Fatal(m)
	}
	c.send(t, map[string]any{"t": "eof", "ch": 3, "stream": 0})
	if _, m := c.readChannel(t, 3); m["t"] != "close" || m["error"] != nil {
		t.Fatal(m)
	}

	sshd.waitOver(t)
	// Rail closes one: its connection to sshd closes.
	sshd.hangUp.Store(false)
	c.open(t, 5)
	c.sendFrame(t, 5, 0, 0, []byte("x"))
	c.readChannel(t, 5)
	c.send(t, map[string]any{"t": "close", "ch": 5})
	sshd.waitOver(t)
	eventually(t, "the channel to go", func() bool { return env.channels() == 0 })

	// A stop ends the sandbox's channels, and says why.
	c.open(t, 7)
	c.sendFrame(t, 7, 0, 0, []byte("x"))
	c.readChannel(t, 7)
	c.send(t, map[string]any{"t": "call", "id": "s1", "method": "stop", "params": map[string]any{"sandbox": "sbx_1"}})
	if _, m := c.readChannel(t, 7); m["t"] != "close" || m["error"] != "the sandbox stopped" {
		t.Fatal(m)
	}
	sshd.waitOver(t)
	if r := c.readType(t, "reply"); r["ok"] != true {
		t.Fatal(r)
	}

	// A delete does too.
	c.open(t, 11)
	c.sendFrame(t, 11, 0, 0, []byte("x"))
	c.readChannel(t, 11)
	c.send(t, map[string]any{"t": "call", "id": "d1", "method": "delete", "params": map[string]any{"sandbox": "sbx_1"}})
	if _, m := c.readChannel(t, 11); m["t"] != "close" || m["error"] != "the sandbox was deleted" {
		t.Fatal(m)
	}
	sshd.waitOver(t)
	if r := c.readType(t, "reply"); r["ok"] != true {
		t.Fatal(r)
	}
	env.create(t, "sbx_1")

	// The control socket dropping ends them all.
	c.open(t, 9)
	c.sendFrame(t, 9, 0, 0, []byte("x"))
	c.readChannel(t, 9)
	close(c.done)
	sshd.waitOver(t)
	eventually(t, "the channel to go", func() bool { return env.channels() == 0 })
}

func TestTCPChannelFlowControl(t *testing.T) {
	sshd := newSSHD(t)
	env, c := tcpHost(t)
	c.open(t, 1)
	const total = 2 * window
	sent := make([]byte, total)
	rand.Read(sent)

	// Rail sends 2 MiB, never more than the window past rail-host's ack.
	var hostAck atomic.Uint64
	done := make(chan struct{})
	go func() {
		defer close(done)
		for off := 0; off < total; off += maxPayload {
			for uint64(off+maxPayload)-hostAck.Load() > window {
				time.Sleep(time.Millisecond)
			}
			if err := c.c.Write(context.Background(), websocket.MessageBinary, frame(1, 0, uint64(off), sent[off:off+maxPayload])); err != nil {
				t.Error(err)
				return
			}
		}
	}()

	var got bytes.Buffer
	var acks []uint64
	read := func(until func() bool, ack bool) {
		railAck := uint64(0)
		for !until() {
			data, m := c.readChannel(t, 1)
			switch {
			case data != nil:
				if off := binary.BigEndian.Uint64(data[5:]); off != uint64(got.Len()) {
					t.Fatalf("a frame at %d after %d bytes", off, got.Len())
				}
				got.Write(data[frameHeader:])
				if ack && uint64(got.Len())-railAck >= window/4 {
					railAck = uint64(got.Len())
					c.send(t, map[string]any{"t": "ack", "ch": 1, "stream": 0, "offset": railAck})
				}
			case m["t"] == "ack":
				off := uint64(m["offset"].(float64))
				acks = append(acks, off)
				hostAck.Store(off)
			default:
				t.Fatal(m)
			}
		}
	}
	// Unacked, rail-host stops at the window.
	read(func() bool { return got.Len() >= window }, false)
	ch := env.h.channel(1)
	time.Sleep(20 * time.Millisecond)
	ch.mu.Lock()
	held := ch.sent
	ch.mu.Unlock()
	if got.Len() != window || held != window {
		t.Fatalf("sent %d, read %d, past a window of %d", held, got.Len(), window)
	}
	// Acked, the rest comes.
	c.send(t, map[string]any{"t": "ack", "ch": 1, "stream": 0, "offset": window})
	read(func() bool { return got.Len() == total && hostAck.Load() == total }, true)
	<-done
	if !bytes.Equal(got.Bytes(), sent) {
		t.Fatal("the bytes changed on the way")
	}
	for _, a := range acks {
		if a%(window/4) != 0 {
			t.Fatalf("acks %v, not every quarter window", acks)
		}
	}
	c.send(t, map[string]any{"t": "close", "ch": 1})
	sshd.waitOver(t)
}

// blockDial holds tcp channels' dials until release, then dials sshd.
func blockDial(t *testing.T, env *testEnv) (release func()) {
	gate := make(chan struct{})
	env.setDial(func(ctx context.Context) (net.Conn, error) {
		<-gate
		return dialSSH(ctx)
	})
	var once sync.Once
	release = func() { once.Do(func() { close(gate) }) }
	t.Cleanup(release)
	return release
}

func TestTCPChannelRefused(t *testing.T) {
	newSSHD(t)
	env, c := tcpHost(t)
	c.send(t, map[string]any{"t": "open", "ch": 1, "kind": "devtools", "sandbox": "sbx_1"})
	if _, m := c.readChannel(t, 1); m["t"] != "close" || !strings.Contains(m["error"].(string), `no "devtools" channel`) {
		t.Fatal(m)
	}
	c.send(t, map[string]any{"t": "open", "ch": 1, "kind": "tcp", "sandbox": "sbx_nope"})
	if _, m := c.readChannel(t, 1); m["t"] != "close" || !strings.Contains(m["error"].(string), `no sandbox "sbx_nope"`) {
		t.Fatal(m)
	}
	c.open(t, 1)
	c.open(t, 1)
	if _, m := c.readChannel(t, 1); m["t"] != "close" || !strings.Contains(m["error"].(string), "open already") {
		t.Fatal(m)
	}
	c.send(t, map[string]any{"t": "close", "ch": 1})
	eventually(t, "the channel to go", func() bool { return env.channels() == 0 })

	// sshd isn't there.
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	ln.Close()
	env.setDial(func(ctx context.Context) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", ln.Addr().String())
	})
	c.open(t, 3)
	if _, m := c.readChannel(t, 3); m["t"] != "close" || !strings.Contains(m["error"].(string), "dialing sshd") {
		t.Fatal(m)
	}
}

func TestTCPChannelProtocolErrors(t *testing.T) {
	newSSHD(t)
	env, c := tcpHost(t)
	blockDial(t, env)
	full := make([]byte, maxPayload)
	cases := []struct {
		send func(ch uint32)
		want string
	}{
		{func(ch uint32) { c.sendFrame(t, ch, 1, 0, []byte("x")) }, "a frame on stream 1"},
		{func(ch uint32) { c.sendFrame(t, ch, 0, 0, make([]byte, maxPayload+1)) }, "over 64 KiB"},
		{func(ch uint32) { c.sendFrame(t, ch, 0, 10, []byte("x")) }, "at 10 when 0 was next"},
		{func(ch uint32) {
			c.send(t, map[string]any{"t": "eof", "ch": ch, "stream": 0})
			c.sendFrame(t, ch, 0, 0, []byte("x"))
		}, "bytes after eof"},
		{func(ch uint32) {
			for off := 0; off < window; off += maxPayload {
				c.sendFrame(t, ch, 0, uint64(off), full)
			}
			c.sendFrame(t, ch, 0, window, []byte("x"))
		}, "more than the window"},
		{func(ch uint32) { c.send(t, map[string]any{"t": "ack", "ch": ch, "stream": 2, "offset": 0}) }, "no stream 2"},
	}
	for i, tc := range cases {
		ch := uint32(2*i + 1)
		c.open(t, ch)
		tc.send(ch)
		if _, m := c.readChannel(t, ch); m["t"] != "close" || !strings.Contains(m["error"].(string), tc.want) {
			t.Fatalf("%s: %v", tc.want, m)
		}
	}
	eventually(t, "the channels to go", func() bool { return env.channels() == 0 })
}

func TestTCPChannelWhileDialing(t *testing.T) {
	sshd := newSSHD(t)
	env, c := tcpHost(t)
	release := blockDial(t, env)
	// What comes before the connection waits for it, and what came already is
	// dropped.
	c.open(t, 1)
	c.sendFrame(t, 1, 0, 0, []byte("abc"))
	c.sendFrame(t, 1, 0, 0, []byte("abcdef"))
	c.sendFrame(t, 1, 0, 2, []byte("cd"))
	c.send(t, map[string]any{"t": "ack", "ch": 1, "stream": 0, "offset": 99})
	// Closed while it dials: the connection closes once made.
	c.open(t, 3)
	c.send(t, map[string]any{"t": "close", "ch": 3})
	// Its reply says rail-host read everything before it.
	if r := c.call(t, "c1", "stop", map[string]any{"sandbox": "nope"}); r["ok"] != true || env.h.channel(3) != nil {
		t.Fatal(r)
	}
	release()
	sshd.waitOver(t)
	var got []byte
	for len(got) < 6 {
		data, m := c.readChannel(t, 1)
		if data == nil {
			t.Fatal(m)
		}
		got = append(got, data[frameHeader:]...)
	}
	if string(got) != "abcdef" {
		t.Fatalf("%q", got)
	}
	// An ack past what was sent counts for what was.
	ch := env.h.channel(1)
	ch.mu.Lock()
	acked, sent := ch.acked, ch.sent
	ch.mu.Unlock()
	if acked != 0 || sent != 6 {
		t.Fatal(acked, sent)
	}
}

// fakeConn is a connection to sshd that fails as asked.
type fakeConn struct {
	net.Conn
	readErr, writeErr, closeWriteErr error
	closed                           chan struct{}
	once                             sync.Once
}

func (f *fakeConn) Read(p []byte) (int, error) {
	if f.readErr != nil {
		return 0, f.readErr
	}
	<-f.closed
	return 0, net.ErrClosed
}

func (f *fakeConn) Write(p []byte) (int, error) {
	if f.writeErr != nil {
		return 0, f.writeErr
	}
	return len(p), nil
}

func (f *fakeConn) CloseWrite() error { return f.closeWriteErr }

func (f *fakeConn) Close() error {
	f.once.Do(func() { close(f.closed) })
	return nil
}

func TestTCPChannelConnFails(t *testing.T) {
	env, c := tcpHost(t)
	conns := make(chan *fakeConn, 1)
	env.setDial(func(context.Context) (net.Conn, error) { return <-conns, nil })

	conns <- &fakeConn{closed: make(chan struct{}), writeErr: errors.New("broken pipe")}
	c.open(t, 1)
	c.sendFrame(t, 1, 0, 0, []byte("x"))
	if _, m := c.readChannel(t, 1); m["t"] != "close" || m["error"] != "writing to sshd: broken pipe" {
		t.Fatal(m)
	}

	conns <- &fakeConn{closed: make(chan struct{}), closeWriteErr: errors.New("not connected")}
	c.open(t, 3)
	c.send(t, map[string]any{"t": "eof", "ch": 3, "stream": 0})
	if _, m := c.readChannel(t, 3); m["t"] != "close" || m["error"] != "closing sshd's side: not connected" {
		t.Fatal(m)
	}

	conns <- &fakeConn{closed: make(chan struct{}), readErr: errors.New("connection reset")}
	c.open(t, 5)
	if _, m := c.readChannel(t, 5); m["t"] != "close" || m["error"] != "reading from sshd: connection reset" {
		t.Fatal(m)
	}
	eventually(t, "the channels to go", func() bool { return env.channels() == 0 })
}

type failWriter struct{}

func (failWriter) Write(context.Context, websocket.MessageType, []byte) error {
	return errors.New("the control socket is gone")
}

// dataConn is a connection to sshd that has bytes to send.
type dataConn struct{ fakeConn }

func (d *dataConn) Read(p []byte) (int, error) { return copy(p, "data"), nil }

func TestTCPChannelSendFails(t *testing.T) {
	env := newTestHost(t, nil)
	ch := &tcpChan{h: env.h, cc: &controlConn{c: failWriter{}, ctx: context.Background()}, id: 1,
		conn: &dataConn{fakeConn{closed: make(chan struct{})}}}
	ch.cond = sync.NewCond(&ch.mu)
	env.h.chans[1] = ch
	ch.read()
	if !ch.over || env.channels() != 0 {
		t.Fatal("the channel outlived its socket")
	}
}

func TestTCPChannelOver(t *testing.T) {
	env := newTestHost(t, nil)
	ch := &tcpChan{h: env.h, id: 1, conn: &dataConn{fakeConn{closed: make(chan struct{})}}, over: true}
	ch.cond = sync.NewCond(&ch.mu)
	// What comes for a channel that is ending is dropped, and its reader stops.
	ch.push(0, 0, []byte("x"))
	ch.read()
	if ch.got != 0 || ch.sent != 0 {
		t.Fatal(ch.got, ch.sent)
	}
}
