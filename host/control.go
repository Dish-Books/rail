package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand/v2"
	"net/http"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
)

// The control socket's messages, docs/sandbox-hosts.md.
type inMsg struct {
	T      string          `json:"t"`
	ID     string          `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
	PingMs int             `json:"ping_ms"`
	// A channel's: open, ack, eof and close.
	Ch      uint32 `json:"ch"`
	Kind    string `json:"kind"`
	Sandbox string `json:"sandbox"`
	Stream  int    `json:"stream"`
	Offset  uint64 `json:"offset"`
}

type helloMsg struct {
	T         string         `json:"t"`
	Version   string         `json:"version"`
	OS        string         `json:"os"`
	Arch      string         `json:"arch"`
	CPUs      int            `json:"cpus"`
	MemoryGB  *int           `json:"memory_gb"`
	Slots     int            `json:"slots"`
	Sandboxes []sandboxState `json:"sandboxes"`
	// sshd's ed25519 host key, as its .pub file has it, for Rail to pin.
	SSHHostKey string `json:"ssh_host_key,omitempty"`
}

type sandboxState struct {
	ID    string `json:"id"`
	State string `json:"state"`
}

type stateMsg struct {
	T       string `json:"t"`
	Sandbox string `json:"sandbox"`
	State   string `json:"state"`
	Reason  string `json:"reason"`
}

type replyMsg struct {
	T      string `json:"t"`
	ID     string `json:"id"`
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

type capacityMsg struct {
	T        string `json:"t"`
	CPUs     int    `json:"cpus"`
	MemoryGB *int   `json:"memory_gb"`
	Slots    int    `json:"slots"`
}

type cachedMsg struct {
	T       string `json:"t"`
	Project string `json:"project"`
	Commit  string `json:"commit"`
	OK      bool   `json:"ok"`
	Error   string `json:"error,omitempty"`
}

// Reconnecting: jittered, from minBackoff doubling to maxBackoff, back to
// minBackoff after a connection Rail welcomed.
var (
	minBackoff = 500 * time.Millisecond
	maxBackoff = 30 * time.Second
)

// The least a ping is given to be answered.
var pingFloor = 5 * time.Second

// frameWriter writes the control socket's frames: a *websocket.Conn, which
// takes writes from any goroutine.
type frameWriter interface {
	Write(ctx context.Context, typ websocket.MessageType, data []byte) error
}

// controlConn is a control socket connection, for what rail-host sends on it.
type controlConn struct {
	c   frameWriter
	ctx context.Context
}

// The largest text frame rail-host sends.
const maxText = 1 << 20

var errTooLarge = errors.New("a text frame over 1 MiB")

func (cc *controlConn) send(v any) error {
	data, _ := json.Marshal(v)
	if len(data) > maxText {
		return errTooLarge
	}
	return cc.write(websocket.MessageText, data)
}

func (cc *controlConn) write(typ websocket.MessageType, data []byte) error {
	ctx, cancel := context.WithTimeout(cc.ctx, 10*time.Second)
	defer cancel()
	return cc.c.Write(ctx, typ, data)
}

// emit tells Rail v, if it is connected; a hello settles anything missed.
func (h *Host) emit(v any) {
	h.mu.Lock()
	cc := h.conn
	h.mu.Unlock()
	if cc != nil {
		_ = cc.send(v)
	}
}

func (h *Host) controlLoop(ctx context.Context) {
	backoff := minBackoff
	for ctx.Err() == nil {
		welcomed, err := h.connectOnce(ctx)
		if ctx.Err() != nil {
			return
		}
		h.logf("control socket: %v", err)
		if welcomed {
			backoff = minBackoff
		}
		wait := backoff/2 + rand.N(backoff/2+1)
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		backoff = min(backoff*2, maxBackoff)
	}
}

// connectOnce dials the control socket and serves it until it drops.
// welcomed reports whether Rail answered hello.
func (h *Host) connectOnce(ctx context.Context) (welcomed bool, err error) {
	cfg := h.reload()
	hdr := http.Header{}
	setAuth(cfg, hdr)
	hdr.Set("X-Rail-Host", version)
	dial, cancel := context.WithTimeout(ctx, 30*time.Second)
	c, resp, err := websocket.Dial(dial, cfg.controlURL(), &websocket.DialOptions{HTTPHeader: hdr, HTTPClient: h.http})
	cancel()
	if err != nil {
		if resp != nil && resp.StatusCode == http.StatusForbidden {
			err = fmt.Errorf("%w: check host_token, and the Access token if it comes through Cloudflare", err)
		}
		return false, err
	}
	defer c.CloseNow()
	c.SetReadLimit(16 << 20)
	conn, drop := context.WithCancel(ctx)
	defer drop()
	cc := &controlConn{c: c, ctx: conn}
	// One that fails shows as the read failing.
	_ = cc.send(h.hello(conn))
	h.background(func() { h.syncCA(conn) })
	defer func() {
		h.mu.Lock()
		if h.conn == cc {
			h.conn = nil
		}
		h.mu.Unlock()
		// Channels last one connection.
		h.closeChannels(func(t *tcpChan) bool { return t.cc == cc }, "")
	}()
	for {
		typ, data, err := c.Read(conn)
		if err != nil {
			return welcomed, err
		}
		if typ == websocket.MessageBinary {
			h.frame(data)
			continue
		}
		var m inMsg
		if json.Unmarshal(data, &m) != nil {
			continue
		}
		switch m.T {
		case "welcome":
			if welcomed {
				continue
			}
			welcomed = true
			h.logf("connected to Rail")
			h.mu.Lock()
			h.conn = cc
			gone := h.gone
			h.gone = nil
			h.mu.Unlock()
			for _, id := range gone {
				_ = cc.send(stateMsg{T: "state", Sandbox: id, State: "gone", Reason: "its user was gone when rail-host started"})
			}
			every := time.Duration(m.PingMs) * time.Millisecond
			if every <= 0 {
				every = 20 * time.Second
			}
			go pinger(conn, c, every, drop)
		case "call":
			go h.handleCall(cc, m)
		case "open":
			h.openChannel(cc, m)
		case "ack", "eof", "close":
			h.channelMsg(m)
		}
	}
}

// setAuth adds what Rail and Cloudflare ask of the host to hdr.
func setAuth(cfg *Config, hdr http.Header) {
	hdr.Set("X-Rail-Host-Token", cfg.HostToken)
	if cfg.AccessClientID != "" {
		hdr.Set("CF-Access-Client-Id", cfg.AccessClientID)
		hdr.Set("CF-Access-Client-Secret", cfg.AccessClientSecret)
	}
}

// pinger pings Rail every every, and drops the connection when a ping goes
// unanswered.
func pinger(ctx context.Context, c *websocket.Conn, every time.Duration, drop context.CancelFunc) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		ping, cancel := context.WithTimeout(ctx, max(every, pingFloor))
		err := c.Ping(ping)
		cancel()
		if err != nil {
			drop()
			return
		}
	}
}

func (h *Host) hello(ctx context.Context) helloMsg {
	cfg := h.config()
	cpus := cfg.CPUs
	if cpus == 0 {
		cpus = runtime.NumCPU()
	}
	mem := h.memoryGB(ctx, cfg)
	h.mu.Lock()
	list := []sandboxState{}
	for id, s := range h.st.Sandboxes {
		st := "stopped"
		if s.Active {
			st = "running"
		}
		list = append(list, sandboxState{ID: id, State: st})
	}
	h.mu.Unlock()
	sort.Slice(list, func(i, j int) bool { return list[i].ID < list[j].ID })
	return helloMsg{T: "hello", Version: version, OS: runtime.GOOS, Arch: runtime.GOARCH, CPUs: cpus, MemoryGB: mem,
		Slots: cfg.Slots, Sandboxes: list, SSHHostKey: sshHostKey()}
}

// Where sshd's ed25519 host key is; a variable so tests can use their own.
var sshHostKeyPath = "/etc/ssh/ssh_host_ed25519_key.pub"

// sshHostKey is sshd's ed25519 host key, or "" when it can't be read.
func sshHostKey() string {
	data, err := os.ReadFile(sshHostKeyPath)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

// memoryGB is what sandboxes may use: the config's, or the Mac's memory less
// 3 GB for macOS and rail-host; nil when it can't be read.
func (h *Host) memoryGB(ctx context.Context, cfg *Config) *int {
	if cfg.MemoryGB > 0 {
		return &cfg.MemoryGB
	}
	out, err := h.sys.Run(ctx, Cmd{Argv: []string{"sysctl", "-n", "hw.memsize"}})
	if err != nil {
		return nil
	}
	b, err := strconv.ParseInt(strings.TrimSpace(string(out)), 10, 64)
	if err != nil {
		return nil
	}
	gb := max(int(b>>30)-3, 1)
	return &gb
}

func (h *Host) handleCall(cc *controlConn, m inMsg) {
	result, err := h.dispatch(m.Method, m.Params)
	r := replyMsg{T: "reply", ID: m.ID, OK: err == nil, Result: result}
	if err != nil {
		h.logf("%s failed: %v", m.Method, err)
		r.Result, r.Error = nil, err.Error()
	}
	if errors.Is(cc.send(r), errTooLarge) {
		_ = cc.send(replyMsg{T: "reply", ID: m.ID, Error: "the reply was over 1 MiB"})
	}
}

// dispatch runs one call, one at a time. Calls run on Run's context, not the
// connection's: one that has started finishes, even if its reply is lost.
func (h *Host) dispatch(method string, params json.RawMessage) (any, error) {
	h.ops.Lock()
	defer h.ops.Unlock()
	switch method {
	case "create":
		return call(h.ctx, params, h.create)
	case "stop":
		return call(h.ctx, params, h.stop)
	case "delete":
		return call(h.ctx, params, h.delete)
	case "cache":
		return call(h.ctx, params, h.cache)
	}
	return nil, fmt.Errorf("unknown method %q", method)
}

func call[P any](ctx context.Context, raw json.RawMessage, f func(context.Context, P) (any, error)) (any, error) {
	var p P
	if err := json.Unmarshal(raw, &p); err != nil {
		return nil, fmt.Errorf("bad params: %w", err)
	}
	return f(ctx, p)
}
