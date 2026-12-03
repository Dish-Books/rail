package main

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
)

const (
	frameHeaderLen  = 13
	maxFramePayload = 64 << 10
	defaultWindow   = 1 << 20
	defaultPingMs   = 20_000

	maxControlMsg = 1 << 20

	maxReadMsg = 16 << 20
)

func encodeFrame(ch uint32, stream uint8, offset uint64, payload []byte) []byte {
	b := make([]byte, frameHeaderLen+len(payload))
	binary.BigEndian.PutUint32(b[0:4], ch)
	b[4] = stream
	binary.BigEndian.PutUint64(b[5:13], offset)
	copy(b[frameHeaderLen:], payload)
	return b
}

func decodeFrame(b []byte) (ch uint32, stream uint8, offset uint64, payload []byte, err error) {
	if len(b) < frameHeaderLen {
		return 0, 0, 0, nil, errors.New("short binary frame")
	}
	if len(b)-frameHeaderLen > maxFramePayload {
		return 0, 0, 0, nil, errors.New("binary frame payload over 64 KiB")
	}
	return binary.BigEndian.Uint32(b[0:4]), b[4], binary.BigEndian.Uint64(b[5:13]), b[frameHeaderLen:], nil
}

type inMsg struct {
	T string `json:"t"`

	Window int64 `json:"window"`
	PingMs int64 `json:"ping_ms"`

	ID json.RawMessage `json:"id"`
	Ch uint32          `json:"ch"`

	Argv []string          `json:"argv"`
	Env  map[string]string `json:"env"`
	Cwd  string            `json:"cwd"`

	StdinPath string `json:"stdin_path"`
	Stderr    string `json:"stderr"`

	Claude bool `json:"claude"`

	Checkout *followSpec `json:"checkout"`

	Out uint64 `json:"out"`
	Err uint64 `json:"err"`

	Signal string `json:"signal"`

	Signature string `json:"signature"`
	Error     string `json:"error"`

	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`

	Path string `json:"path"`

	Mode   fileMode `json:"mode"`
	Size   *int64   `json:"size"`
	SHA256 string   `json:"sha256"`

	Stream uint8  `json:"stream"`
	Offset uint64 `json:"offset"`

	Code *int `json:"code"`

	Kind    string `json:"kind"`
	Service string `json:"service"`

	Port int `json:"port"`

	Status  int                 `json:"status"`
	Headers map[string][]string `json:"headers"`
}

type fileSpec struct {
	Path string   `json:"path"`
	Data string   `json:"data"`
	Mode fileMode `json:"mode"`
}

type fileMode uint32

func (m *fileMode) UnmarshalJSON(b []byte) error {
	if string(b) == "null" {
		*m = 0
		return nil
	}
	var s string
	if err := json.Unmarshal(b, &s); err == nil {
		v, err := strconv.ParseUint(s, 8, 32)
		if err != nil {
			return fmt.Errorf("file mode %q: %w", s, err)
		}
		*m = fileMode(v)
		return nil
	}
	var n uint32
	if err := json.Unmarshal(b, &n); err != nil {
		return fmt.Errorf("file mode %s: %w", b, err)
	}
	*m = fileMode(n)
	return nil
}

type helloProc struct {
	ID    json.RawMessage `json:"id"`
	State string          `json:"state"`
	Out   int64           `json:"out"`
	Err   int64           `json:"err"`
}

type helloMsg struct {
	T      string      `json:"t"`
	Runner string      `json:"runner"`
	OS     string      `json:"os"`
	Arch   string      `json:"arch"`
	Procs  []helloProc `json:"procs"`
}

type startedMsg struct {
	T   string          `json:"t"`
	ID  json.RawMessage `json:"id"`
	PID int             `json:"pid"`
}

type exitMsg struct {
	T      string          `json:"t"`
	ID     json.RawMessage `json:"id"`
	Code   int             `json:"code"`
	Signal *string         `json:"signal"`
	OOM    bool            `json:"oom"`
	Out    int64           `json:"out"`
	Err    int64           `json:"err"`
}

type openMsg struct {
	T       string `json:"t"`
	Ch      uint32 `json:"ch"`
	Kind    string `json:"kind"`
	Service string `json:"service,omitempty"`

	Proc    json.RawMessage     `json:"proc,omitempty"`
	Method  string              `json:"method,omitempty"`
	Path    string              `json:"path,omitempty"`
	Headers map[string][]string `json:"headers,omitempty"`
}

type signMsg struct {
	T       string `json:"t"`
	ID      int64  `json:"id"`
	Payload string `json:"payload"`
}

type replyMsg struct {
	T      string          `json:"t"`
	ID     json.RawMessage `json:"id"`
	OK     bool            `json:"ok"`
	Result any             `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
}

type ackMsg struct {
	T      string `json:"t"`
	Ch     uint32 `json:"ch"`
	Stream uint8  `json:"stream"`
	Offset uint64 `json:"offset"`
}

type eofMsg struct {
	T      string `json:"t"`
	Ch     uint32 `json:"ch"`
	Stream uint8  `json:"stream"`

	Size   *int64 `json:"size,omitempty"`
	SHA256 string `json:"sha256,omitempty"`
}

type closeMsg struct {
	T     string `json:"t"`
	Ch    uint32 `json:"ch"`
	Error string `json:"error,omitempty"`
	Code  *int   `json:"code,omitempty"`
}
