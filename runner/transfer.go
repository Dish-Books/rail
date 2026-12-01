package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sync"
)

// Files go between Rail and the sandbox on channels, as binary frames on
// stream 0, never inline in a control message: Rail's WebSocket server drops
// the whole connection on a frame over its limit.
//
// put: Rail sends {"t":"put","ch","path","mode","size","sha256"}, the bytes,
// then eof. The runner writes them to a temp file beside path, acking as it
// writes, and on eof checks size and SHA-256, fsyncs, sets mode and renames
// it into place, then closes the channel (with an error if anything failed).
//
// get: Rail sends {"t":"get","ch","path"}. The runner sends the file's bytes,
// then eof with their size and SHA-256, and Rail closes the channel. A file
// that isn't there is a close with "missing" and code 404.

const missingCode = 404

func (s *session) pendingPuts() []chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]chan struct{}, 0, len(s.puts))
	for _, done := range s.puts {
		out = append(out, done)
	}
	return out
}

// putChan writes one file Rail sends.
type putChan struct {
	s      *session
	ch     uint32
	path   string
	mode   fs.FileMode
	size   uint64
	sum    []byte
	ctx    context.Context
	cancel context.CancelFunc
	done   chan struct{}

	mu     sync.Mutex
	recv   uint64
	q      [][]byte
	eof    bool
	failed string // why the bytes Rail sent can't make the file
	notify chan struct{}
}

func (d *daemon) put(s *session, m inMsg) {
	fail := func(why string) {
		_ = s.sendJSON(closeMsg{T: "close", Ch: m.Ch, Error: why})
	}
	if !filepath.IsAbs(m.Path) {
		fail(fmt.Sprintf("put: path %q must be absolute", m.Path))
		return
	}
	if m.Size == nil || *m.Size < 0 {
		fail("put: no size")
		return
	}
	sum, err := hex.DecodeString(m.SHA256)
	if err != nil || len(sum) != sha256.Size {
		fail(fmt.Sprintf("put: sha256 %q is not a SHA-256 in hex", m.SHA256))
		return
	}
	mode := fs.FileMode(m.Mode) & fs.ModePerm
	if mode == 0 {
		mode = 0o644
	}
	ctx, cancel := context.WithCancel(s.ctx)
	p := &putChan{
		s: s, ch: m.Ch, path: filepath.Clean(m.Path), mode: mode, size: uint64(*m.Size), sum: sum,
		ctx: ctx, cancel: cancel, done: make(chan struct{}), notify: make(chan struct{}, 1),
	}
	// Registered here, on the reader, so the frames behind it find it.
	s.register(m.Ch, p)
	s.mu.Lock()
	s.puts[m.Ch] = p.done
	s.mu.Unlock()
	go p.run()
}

func (p *putChan) wake() {
	select {
	case p.notify <- struct{}{}:
	default:
	}
}

func (p *putChan) onData(stream uint8, off uint64, b []byte) {
	if stream != 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.eof || p.failed != "" {
		return
	}
	end := off + uint64(len(b))
	switch {
	case end <= p.recv:
		return // a frame sent again
	case off > p.recv:
		p.failed = "missing bytes"
	case end > p.size:
		p.failed = fmt.Sprintf("more than the %d bytes put said", p.size)
	default:
		p.q = append(p.q, append([]byte(nil), b[p.recv-off:]...))
		p.recv = end
	}
	p.wake()
}

func (p *putChan) onAck(uint8, uint64) {}

func (p *putChan) onEOF(stream uint8) {
	if stream != 0 {
		return
	}
	p.mu.Lock()
	p.eof = true
	p.mu.Unlock()
	p.wake()
}

// onClose is Rail giving up on the put: the temp file goes.
func (p *putChan) onClose(inMsg) { p.cancel() }
func (p *putChan) stop()         { p.cancel() }

func (p *putChan) run() {
	defer func() {
		p.s.mu.Lock()
		delete(p.s.puts, p.ch)
		p.s.mu.Unlock()
		close(p.done)
	}()
	err := p.write()
	p.s.unregister(p.ch, p)
	if p.ctx.Err() != nil {
		return // Rail closed it, or the connection is gone
	}
	p.cancel()
	if err != nil {
		p.s.d.log.Printf("put %s: %v", p.path, err)
		_ = p.s.sendJSON(closeMsg{T: "close", Ch: p.ch, Error: err.Error()})
		return
	}
	_ = p.s.sendJSON(closeMsg{T: "close", Ch: p.ch})
}

// write takes the bytes into a temp file beside the path and, once they are
// all there and check out, renames it into place.
func (p *putChan) write() (err error) {
	dir := filepath.Dir(p.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, "."+filepath.Base(p.path)+".rail-put-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer func() {
		if f != nil {
			f.Close()
		}
		if err != nil {
			os.Remove(tmp)
		}
	}()

	h := sha256.New()
	var written, acked uint64
	window := uint64(p.s.window.Load())
	ack := func() {
		acked = written
		_ = p.s.sendJSON(ackMsg{T: "ack", Ch: p.ch, Stream: 0, Offset: acked})
	}
	for {
		p.mu.Lock()
		q := p.q
		p.q = nil
		eof, failed := p.eof, p.failed
		p.mu.Unlock()
		if failed != "" {
			return errors.New(failed)
		}
		for _, b := range q {
			if _, err := f.Write(b); err != nil {
				return err
			}
			h.Write(b)
			written += uint64(len(b))
			if written-acked >= window/4 {
				ack()
			}
		}
		if len(q) > 0 {
			if written > acked {
				ack()
			}
			continue
		}
		if eof {
			break
		}
		select {
		case <-p.notify:
		case <-p.ctx.Done():
			return p.ctx.Err()
		}
	}

	if written != p.size {
		return fmt.Errorf("got %d bytes, put said %d", written, p.size)
	}
	if got := h.Sum(nil); !bytes.Equal(got, p.sum) {
		return fmt.Errorf("sha256 mismatch: got %x, put said %x", got, p.sum)
	}
	if err := f.Chmod(p.mode); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		f = nil
		return err
	}
	f = nil
	if err := os.Rename(tmp, p.path); err != nil {
		return err
	}
	// The rename itself survives a crash once the folder is synced.
	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		d.Close()
	}
	return nil
}

// getChan sends one file to Rail.
type getChan struct {
	s      *session
	ch     uint32
	path   string
	ctx    context.Context
	cancel context.CancelFunc
	out    *flow
}

func (d *daemon) get(s *session, m inMsg) {
	if !filepath.IsAbs(m.Path) {
		_ = s.sendJSON(closeMsg{T: "close", Ch: m.Ch, Error: fmt.Sprintf("get: path %q must be absolute", m.Path)})
		return
	}
	ctx, cancel := context.WithCancel(s.ctx)
	g := &getChan{s: s, ch: m.Ch, path: m.Path, ctx: ctx, cancel: cancel, out: newFlow(0)}
	// Registered here, on the reader, so Rail's acks find it.
	s.register(m.Ch, g)
	go g.run()
}

func (g *getChan) onData(uint8, uint64, []byte) {}
func (g *getChan) onEOF(uint8)                  {}
func (g *getChan) onClose(inMsg)                { g.cancel() }
func (g *getChan) stop()                        { g.cancel() }
func (g *getChan) onAck(stream uint8, off uint64) {
	if stream == 0 {
		g.out.ack(off)
	}
}

// fail closes the channel with why, and code when there is one.
func (g *getChan) fail(why string, code *int) {
	g.s.unregister(g.ch, g)
	g.cancel()
	_ = g.s.sendJSON(closeMsg{T: "close", Ch: g.ch, Error: why, Code: code})
}

func (g *getChan) run() {
	f, err := os.Open(g.path)
	if errors.Is(err, fs.ErrNotExist) {
		code := missingCode
		g.fail("missing", &code)
		return
	}
	if err != nil {
		g.fail(err.Error(), nil)
		return
	}
	defer f.Close()
	if st, err := f.Stat(); err != nil {
		g.fail(err.Error(), nil)
		return
	} else if st.IsDir() {
		g.fail(g.path+" is a folder", nil)
		return
	}

	// What is sent is what is hashed, so a file still growing (a transcript)
	// arrives as whatever it was while it was read, and checks out.
	h := sha256.New()
	var sent uint64
	buf := make([]byte, maxFramePayload)
	for {
		room, err := g.out.room(g.ctx, sent, g.s.window.Load())
		if err != nil {
			return
		}
		n, err := f.Read(buf[:room])
		if n > 0 {
			if serr := g.s.sendFrame(g.ctx, g.ch, 0, sent, buf[:n]); serr != nil {
				return
			}
			h.Write(buf[:n])
			sent += uint64(n)
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			g.fail(err.Error(), nil)
			return
		}
	}
	size := int64(sent)
	// The channel stays open until Rail closes it.
	_ = g.s.sendJSON(eofMsg{T: "eof", Ch: g.ch, Stream: 0, Size: &size, SHA256: hex.EncodeToString(h.Sum(nil))})
}
