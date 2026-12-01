package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// The control socket's tcp channels (docs/sandbox-hosts.md). Rail opens one
// for each SSH connection a task's pod makes to the Mac, and rail-host carries
// it to sshd on loopback. Bytes go both ways as binary frames on stream 0,
// with docs/sandbox-socket.md's flow control.

const (
	// A binary frame's header: channel u32, stream u8, offset u64.
	frameHeader = 13
	maxPayload  = 64 << 10
	// How far past the receiver's last ack a sender may be, per stream and
	// direction. The receiver acks at least every quarter of it.
	window = 1 << 20
)

// Where a tcp channel goes: sshd, as macOS's Remote Login serves it; a
// variable so tests can use their own.
var sshAddr = "127.0.0.1:22"

// dialSSH is how a Host dials a tcp channel's connection, unless a test
// stands in for it.
func dialSSH(ctx context.Context) (net.Conn, error) {
	d := net.Dialer{Timeout: 10 * time.Second}
	return d.DialContext(ctx, "tcp", sshAddr)
}

type ackMsg struct {
	T      string `json:"t"`
	Ch     uint32 `json:"ch"`
	Stream int    `json:"stream"`
	Offset uint64 `json:"offset"`
}

type eofMsg struct {
	T      string `json:"t"`
	Ch     uint32 `json:"ch"`
	Stream int    `json:"stream"`
}

type closeMsg struct {
	T     string `json:"t"`
	Ch    uint32 `json:"ch"`
	Error string `json:"error,omitempty"`
}

// tcpChan is one tcp channel: a connection to sshd for a sandbox's user.
type tcpChan struct {
	h       *Host
	cc      *controlConn
	id      uint32
	sandbox string
	dial    func(context.Context) (net.Conn, error)

	mu   sync.Mutex
	cond *sync.Cond
	// nil until it is dialed.
	conn net.Conn
	over bool

	// Rail to sshd: what came and isn't written yet, whether Rail sent eof,
	// how much came, was written and was acked, and whether the eof was
	// passed on.
	queue           [][]byte
	railEOF         bool
	got, wrote, ack uint64
	wroteEOF        bool

	// sshd to Rail: how much was sent and Rail acked, and whether sshd's eof
	// was passed on.
	sent, acked uint64
	sentEOF     bool
}

// openChannel takes Rail's open. The channel is in place before it is
// dialed, so what Rail sends straight after waits for the connection.
func (h *Host) openChannel(cc *controlConn, m inMsg) {
	why := ""
	h.mu.Lock()
	s := h.st.Sandboxes[m.Sandbox]
	switch {
	case m.Kind != "tcp":
		why = fmt.Sprintf("rail-host opens no %q channel", m.Kind)
	case s == nil:
		why = fmt.Sprintf("no sandbox %q", m.Sandbox)
	case h.chans[m.Ch] != nil:
		why = fmt.Sprintf("channel %d is open already", m.Ch)
	}
	if why != "" {
		h.mu.Unlock()
		_ = cc.send(closeMsg{T: "close", Ch: m.Ch, Error: why})
		return
	}
	t := &tcpChan{h: h, cc: cc, id: m.Ch, sandbox: s.ID, dial: h.dial}
	t.cond = sync.NewCond(&t.mu)
	h.chans[m.Ch] = t
	// The Mac is the task's while it has a connection.
	if !s.Active {
		s.Active = true
		h.save()
	}
	h.mu.Unlock()
	h.background(t.run)
}

// frame takes a binary frame from Rail. One for no channel, as one that has
// just closed, is dropped.
func (h *Host) frame(data []byte) {
	if len(data) < frameHeader {
		return
	}
	if t := h.channel(binary.BigEndian.Uint32(data)); t != nil {
		t.push(data[4], binary.BigEndian.Uint64(data[5:frameHeader]), data[frameHeader:])
	}
}

// channelMsg takes Rail's ack, eof or close.
func (h *Host) channelMsg(m inMsg) {
	t := h.channel(m.Ch)
	switch {
	case t == nil:
	case m.T == "close":
		t.end(false, "")
	case m.Stream != 0:
		t.end(true, fmt.Sprintf("a tcp channel has no stream %d", m.Stream))
	case m.T == "ack":
		t.mu.Lock()
		t.acked = max(t.acked, min(m.Offset, t.sent))
		t.cond.Broadcast()
		t.mu.Unlock()
	default:
		t.mu.Lock()
		t.railEOF = true
		t.cond.Broadcast()
		t.mu.Unlock()
	}
}

func (h *Host) channel(ch uint32) *tcpChan {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.chans[ch]
}

// closeChannels ends the channels match picks, telling Rail why unless why
// is "".
func (h *Host) closeChannels(match func(*tcpChan) bool, why string) {
	h.mu.Lock()
	var ending []*tcpChan
	for _, t := range h.chans {
		if match(t) {
			ending = append(ending, t)
		}
	}
	h.mu.Unlock()
	for _, t := range ending {
		t.end(why != "", why)
	}
}

// run dials sshd, then carries bytes both ways until the channel ends.
func (t *tcpChan) run() {
	// A cache build gives way to the sandbox.
	t.h.stopBuild()
	conn, err := t.dial(t.cc.ctx)
	if err != nil {
		t.end(true, "dialing sshd: "+err.Error())
		return
	}
	t.mu.Lock()
	if t.over {
		t.mu.Unlock()
		conn.Close()
		return
	}
	t.conn = conn
	t.mu.Unlock()
	t.h.background(t.write)
	t.read()
}

// push queues what Rail sent for sshd. Rail may resend what it sent before,
// which is dropped; a gap, a stream other than 0, a frame over 64 KiB, bytes
// after eof or past the window end the channel.
func (t *tcpChan) push(stream byte, off uint64, p []byte) {
	t.mu.Lock()
	why := ""
	switch {
	case t.over:
	case stream != 0:
		why = fmt.Sprintf("a frame on stream %d", stream)
	case len(p) > maxPayload:
		why = "a frame over 64 KiB"
	case off > t.got:
		why = fmt.Sprintf("a frame at %d when %d was next", off, t.got)
	case off+uint64(len(p)) <= t.got:
		// All of it came already.
	case t.railEOF:
		why = "bytes after eof"
	case off+uint64(len(p))-t.ack > window:
		why = "more than the window past rail-host's ack"
	default:
		p = p[t.got-off:]
		t.got += uint64(len(p))
		t.queue = append(t.queue, p)
		t.cond.Broadcast()
	}
	t.mu.Unlock()
	if why != "" {
		t.end(true, "Rail sent "+why)
	}
}

// write writes what Rail sends to sshd, acking it once written, and passes
// Rail's eof on once everything before it is.
func (t *tcpChan) write() {
	for {
		t.mu.Lock()
		for !t.over && len(t.queue) == 0 && !t.railEOF {
			t.cond.Wait()
		}
		if t.over {
			t.mu.Unlock()
			return
		}
		if len(t.queue) == 0 {
			t.wroteEOF = true
			done := t.sentEOF
			t.mu.Unlock()
			var err error
			if cw, ok := t.conn.(interface{ CloseWrite() error }); ok {
				err = cw.CloseWrite()
			}
			if err != nil {
				t.end(true, "closing sshd's side: "+err.Error())
			} else if done {
				t.end(true, "")
			}
			return
		}
		p := t.queue[0]
		t.queue = t.queue[1:]
		t.mu.Unlock()
		if _, err := t.conn.Write(p); err != nil {
			t.end(true, "writing to sshd: "+err.Error())
			return
		}
		t.mu.Lock()
		t.wrote += uint64(len(p))
		ack := t.wrote-t.ack >= window/4
		if ack {
			t.ack = t.wrote
		}
		off := t.ack
		t.mu.Unlock()
		if ack {
			_ = t.cc.send(ackMsg{T: "ack", Ch: t.id, Stream: 0, Offset: off})
		}
	}
}

// read sends what sshd says to Rail, never more than the window past Rail's
// ack, and passes sshd's eof on.
func (t *tcpChan) read() {
	buf := make([]byte, frameHeader+maxPayload)
	binary.BigEndian.PutUint32(buf, t.id)
	for {
		t.mu.Lock()
		for !t.over && t.sent-t.acked >= window {
			t.cond.Wait()
		}
		if t.over {
			t.mu.Unlock()
			return
		}
		room := min(maxPayload, window-(t.sent-t.acked))
		binary.BigEndian.PutUint64(buf[5:], t.sent)
		t.mu.Unlock()
		n, err := t.conn.Read(buf[frameHeader : frameHeader+room])
		if n > 0 {
			if werr := t.cc.write(websocket.MessageBinary, buf[:frameHeader+n]); werr != nil {
				t.end(true, "sending to Rail: "+werr.Error())
				return
			}
			t.mu.Lock()
			t.sent += uint64(n)
			t.mu.Unlock()
		}
		if err == io.EOF {
			_ = t.cc.send(eofMsg{T: "eof", Ch: t.id, Stream: 0})
			t.mu.Lock()
			t.sentEOF = true
			done := t.wroteEOF
			t.mu.Unlock()
			if done {
				t.end(true, "")
			}
			return
		}
		if err != nil {
			t.end(true, "reading from sshd: "+err.Error())
			return
		}
	}
}

// end ends the channel once: it closes the connection to sshd and, when
// notify says so, tells Rail, with why when it failed.
func (t *tcpChan) end(notify bool, why string) {
	t.mu.Lock()
	if t.over {
		t.mu.Unlock()
		return
	}
	t.over = true
	conn := t.conn
	t.cond.Broadcast()
	t.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
	t.h.mu.Lock()
	if t.h.chans[t.id] == t {
		delete(t.h.chans, t.id)
	}
	t.h.mu.Unlock()
	if notify {
		_ = t.cc.send(closeMsg{T: "close", Ch: t.id, Error: why})
	}
}
