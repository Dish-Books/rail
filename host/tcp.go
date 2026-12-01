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

const (
	frameHeader = 13
	maxPayload  = 64 << 10

	window = 1 << 20
)

var sshAddr = "127.0.0.1:22"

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

type tcpChan struct {
	h       *Host
	cc      *controlConn
	id      uint32
	sandbox string
	dial    func(context.Context) (net.Conn, error)

	mu   sync.Mutex
	cond *sync.Cond

	conn net.Conn
	over bool

	queue           [][]byte
	railEOF         bool
	got, wrote, ack uint64
	wroteEOF        bool

	sent, acked uint64
	sentEOF     bool
}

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

	if !s.Active {
		s.Active = true
		h.save()
	}
	h.mu.Unlock()
	h.background(t.run)
}

func (h *Host) frame(data []byte) {
	if len(data) < frameHeader {
		return
	}
	if t := h.channel(binary.BigEndian.Uint32(data)); t != nil {
		t.push(data[4], binary.BigEndian.Uint64(data[5:frameHeader]), data[frameHeader:])
	}
}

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

func (t *tcpChan) run() {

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
