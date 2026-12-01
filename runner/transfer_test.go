package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func randomBytes(t *testing.T, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

// noTempFiles fails if a put left anything of its own in dir.
func noTempFiles(t *testing.T, dir string) {
	t.Helper()
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if strings.Contains(e.Name(), ".rail-put-") {
			t.Errorf("temp file left: %s", e.Name())
		}
	}
}

// A 20 MB file goes each way in 64 KiB frames, never in one message.
func TestPutAndGetALargeFile(t *testing.T) {
	r := newFakeRail(t)
	startDaemon(t, r, "")
	fc := r.next(t)

	data := randomBytes(t, 20_000_000)
	dir := filepath.Join(t.TempDir(), "a", "b")
	target := filepath.Join(dir, "transcript.jsonl")
	if m := fc.putFile(t, 1, target, 0o640, data, ""); m.str("error") != "" || m["code"] != nil {
		t.Fatalf("put: %v", m)
	}
	got, err := os.ReadFile(target)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatalf("put wrote %d bytes (%v), want %d", len(got), err, len(data))
	}
	if st, _ := os.Stat(target); st.Mode().Perm() != 0o640 {
		t.Errorf("mode %o", st.Mode().Perm())
	}
	noTempFiles(t, dir)

	// A put over an existing file replaces it.
	if m := fc.putFile(t, 3, target, 0o600, []byte("short"), ""); m.str("error") != "" {
		t.Fatalf("second put: %v", m)
	}
	if got := readT(t, target); got != "short" {
		t.Fatalf("replaced with %q", got)
	}
	if m := fc.putFile(t, 5, target, 0o600, data, ""); m.str("error") != "" {
		t.Fatalf("third put: %v", m)
	}

	back, eof, closed := fc.getFile(t, 7, target)
	if closed != nil {
		t.Fatalf("get closed: %v", closed)
	}
	if !bytes.Equal(back, data) {
		t.Fatalf("got %d bytes back, want %d", len(back), len(data))
	}
	if eof.num("size") != int64(len(data)) || eof.str("sha256") != sha256Hex(data) || eof.num("stream") != 0 {
		t.Fatalf("eof %v", eof)
	}

	// An empty file goes both ways too.
	empty := filepath.Join(dir, "empty")
	if m := fc.putFile(t, 9, empty, 0, nil, ""); m.str("error") != "" {
		t.Fatalf("empty put: %v", m)
	}
	if st, err := os.Stat(empty); err != nil || st.Size() != 0 || st.Mode().Perm() != 0o644 {
		t.Fatalf("empty file %v %v", st, err)
	}
	back, eof, _ = fc.getFile(t, 11, empty)
	if len(back) != 0 || eof == nil || eof.num("size") != 0 || eof.str("sha256") != sha256Hex(nil) {
		t.Fatalf("empty get %d bytes, eof %v", len(back), eof)
	}
}

func TestGetMissingFile(t *testing.T) {
	r := newFakeRail(t)
	startDaemon(t, r, "")
	fc := r.next(t)
	dir := t.TempDir()
	_, eof, closed := fc.getFile(t, 1, filepath.Join(dir, "nope"))
	if eof != nil || closed.str("error") != "missing" || closed.num("code") != 404 {
		t.Fatalf("missing: eof %v close %v", eof, closed)
	}
	for _, path := range []string{dir, "relative"} {
		_, eof, closed = fc.getFile(t, 3, path)
		if eof != nil || closed.str("error") == "" || closed["code"] != nil {
			t.Fatalf("%s: eof %v close %v", path, eof, closed)
		}
	}
}

func TestPutThatDoesNotCheckOut(t *testing.T) {
	r := newFakeRail(t)
	r.window = 128 << 10
	startDaemon(t, r, "")
	fc := r.next(t)
	dir := t.TempDir()
	target := filepath.Join(dir, "f")
	if err := os.WriteFile(target, []byte("before"), 0o644); err != nil {
		t.Fatal(err)
	}
	data := randomBytes(t, 1_000_000)

	m := fc.putFile(t, 1, target, 0o644, data, sha256Hex([]byte("something else")))
	if !strings.Contains(m.str("error"), "sha256") {
		t.Fatalf("hash mismatch: %v", m)
	}
	if got := readT(t, target); got != "before" {
		t.Fatalf("a bad put replaced the file: %d bytes", len(got))
	}
	noTempFiles(t, dir)

	// Fewer bytes than size, then more.
	fc.send(msg{"t": "put", "ch": 3, "path": target, "size": 10, "sha256": sha256Hex([]byte("0123456789"))})
	fc.sendFrame(3, 0, 0, []byte("01234"))
	fc.send(msg{"t": "eof", "ch": 3, "stream": 0})
	if m := fc.chMsg(t, 3); m.str("t") == "ack" {
		m = fc.chMsg(t, 3)
		if m.str("t") != "close" || !strings.Contains(m.str("error"), "5 bytes") {
			t.Fatalf("short put: %v", m)
		}
	} else if !strings.Contains(m.str("error"), "5 bytes") {
		t.Fatalf("short put: %v", m)
	}
	fc.send(msg{"t": "put", "ch": 5, "path": target, "size": 3, "sha256": sha256Hex([]byte("abc"))})
	fc.sendFrame(5, 0, 0, []byte("abcdef"))
	if m := fc.chMsg(t, 5); !strings.Contains(m.str("error"), "more than") {
		t.Fatalf("long put: %v", m)
	}
	// Rail giving up part way leaves nothing behind.
	fc.send(msg{"t": "put", "ch": 7, "path": target, "size": 10, "sha256": sha256Hex([]byte("0123456789"))})
	fc.sendFrame(7, 0, 0, []byte("01234"))
	fc.send(msg{"t": "close", "ch": 7, "error": "gave up"})
	// Bad requests are refused at once.
	for ch, m := range map[uint32]msg{
		9:  {"path": "relative", "size": 0, "sha256": sha256Hex(nil)},
		11: {"path": target, "sha256": sha256Hex(nil)},
		13: {"path": target, "size": 0, "sha256": "xyz"},
	} {
		m["t"], m["ch"] = "put", ch
		fc.send(m)
		if c := fc.chMsg(t, ch); c.str("t") != "close" || c.str("error") == "" {
			t.Fatalf("bad put %v: %v", m, c)
		}
	}
	if got := readT(t, target); got != "before" {
		t.Fatalf("file now %q", got)
	}
	waitFor(t, func() bool {
		entries, _ := os.ReadDir(dir)
		return len(entries) == 1
	}, "the abandoned put's temp file to go")
}

// The runner never sends a text frame over 1 MiB: an error is cut short, and
// a reply that can't be cut fails instead (the fake checks every frame).
func TestControlMessagesStayUnder1MiB(t *testing.T) {
	r := newFakeRail(t)
	startDaemon(t, r, "")
	fc := r.next(t)

	huge := "relative/" + strings.Repeat("x", 2<<20)
	fc.send(msg{"t": "put", "ch": 1, "path": huge, "size": 0, "sha256": sha256Hex(nil)})
	if m := fc.chMsg(t, 1); m.str("t") != "close" || m.str("error") == "" {
		t.Fatalf("close %v", m)
	}
	if m := fc.call(t, "checkout", map[string]any{"path": huge, "branch": "feature"}); m["ok"] != false || len(m.str("error")) > maxErrorText+10 {
		t.Fatalf("checkout: ok %v, %d-byte error", m["ok"], len(m.str("error")))
	}
	// The connection is still up.
	if m := fc.call(t, "nope", nil); m["ok"] != false {
		t.Fatalf("after: %v", m)
	}

	d := newDaemon(config{Log: log.New(io.Discard, "", 0)})
	s := newSession(context.Background(), d, nil)
	if err := s.sendJSON(replyMsg{T: "reply", ID: []byte("1"), OK: true, Result: strings.Repeat("x", 2<<20)}); !errors.Is(err, errControlTooLarge) {
		t.Fatalf("a large reply: %v", err)
	}
}

func sshProxy(t *testing.T, td *testDaemon, stdin io.Reader) (*exec.Cmd, *bytes.Buffer, *bytes.Buffer) {
	t.Helper()
	cmd := exec.Command(filepath.Join(td.state, "bin", "rail-runner"), "ssh-proxy", "mac", "22")
	cmd.Env = append(os.Environ(), "RAIL_RUNNER_STATE="+td.state)
	cmd.Stdin = stdin
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	return cmd, &out, &errOut
}

func waitCmd(t *testing.T, cmd *exec.Cmd) error {
	t.Helper()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return err
	case <-time.After(20 * time.Second):
		t.Fatal("ssh-proxy did not exit")
		return nil
	}
}

// ssh-proxy carries bytes both ways through a mac channel: the fake's Mac
// echoes what it gets, keeping within the window.
func TestSSHProxyBridgesToTheMac(t *testing.T) {
	r := newFakeRail(t)
	r.window = 128 << 10
	td := startDaemon(t, r, "")
	fc := r.next(t)

	input := randomBytes(t, 1_000_000)
	cmd, out, errOut := sshProxy(t, td, bytes.NewReader(input))

	open := fc.waitMsg(t, "open")
	ch := uint32(open.num("ch"))
	if open.str("kind") != "mac" || ch%2 != 0 || ch == 0 {
		t.Fatalf("open %v", open)
	}
	window := uint64(r.window)
	var got, pending []byte
	var echoed, runnerAcked uint64
	inEOF := false
	for !inEOF || len(pending) > 0 {
		for len(pending) > 0 && echoed-runnerAcked < window {
			n := min(uint64(len(pending)), maxFramePayload, window-(echoed-runnerAcked))
			fc.sendFrame(ch, 0, echoed, pending[:n])
			pending = pending[n:]
			echoed += n
		}
		if inEOF && len(pending) == 0 {
			break
		}
		e := fc.next(t)
		if f := e.frame; f != nil && f.ch == ch {
			if f.stream != 0 || f.off != uint64(len(got)) {
				t.Fatalf("frame on stream %d at %d, expected %d", f.stream, f.off, len(got))
			}
			got = append(got, f.data...)
			pending = append(pending, f.data...)
			fc.send(msg{"t": "ack", "ch": ch, "stream": 0, "offset": len(got)})
			continue
		}
		if m := e.msg; m != nil && uint32(m.num("ch")) == ch {
			switch m.str("t") {
			case "ack":
				runnerAcked = uint64(m.num("offset"))
			case "eof":
				inEOF = true
			default:
				t.Fatalf("mac channel: %v", m)
			}
		}
	}
	fc.send(msg{"t": "eof", "ch": ch, "stream": 0})
	fc.send(msg{"t": "close", "ch": ch})
	if err := waitCmd(t, cmd); err != nil {
		t.Fatalf("ssh-proxy: %v: %s", err, errOut)
	}
	if !bytes.Equal(got, input) || !bytes.Equal(out.Bytes(), input) {
		t.Fatalf("Rail got %d bytes and ssh-proxy wrote %d, want %d", len(got), out.Len(), len(input))
	}
}

func TestSSHProxyWithoutAMacGrant(t *testing.T) {
	r := newFakeRail(t)
	td := startDaemon(t, r, "")
	fc := r.next(t)

	// A stdin that stays open: ssh-proxy ends on Rail's word alone.
	stdin, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	cmd, _, errOut := sshProxy(t, td, stdin)
	stdin.Close()
	open := fc.waitMsg(t, "open")
	fc.send(msg{"t": "close", "ch": open.num("ch"), "error": "no Mac grant for this sandbox"})
	err = waitCmd(t, cmd)
	var ee *exec.ExitError
	if !errors.As(err, &ee) || ee.ExitCode() == 0 {
		t.Fatalf("ssh-proxy exited %v", err)
	}
	if !strings.Contains(errOut.String(), "no Mac grant for this sandbox") {
		t.Fatalf("stderr %q", errOut)
	}
}
