package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

// Where sshd's TrustedUserCAKeys is (mac/sshd-rail-host.conf); a variable so
// tests can use their own.
var caPath = "/etc/rail-host/ssh_ca.pub"

// The most of Rail's CA rail-host takes.
const maxCA = 64 << 10

// syncCA fetches the certificate authority Rail signs grants' keys with, and
// installs it as sshd's TrustedUserCAKeys when it changed. sshd reads it at
// each login, so nothing restarts. One that can't be fetched leaves the one
// installed.
func (h *Host) syncCA(ctx context.Context) {
	if err := h.fetchCA(ctx); err != nil {
		h.logf("Rail's SSH CA: %v", err)
	}
}

func (h *Host) fetchCA(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	resp, err := h.get(ctx, h.config(), "/host/ssh-ca")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("Rail answered %s", resp.Status)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxCA+1))
	if err != nil {
		return err
	}
	if len(body) > maxCA {
		return fmt.Errorf("Rail sent over %d bytes", maxCA)
	}
	keys, err := caKeys(body)
	if err != nil {
		return err
	}
	if old, _ := os.ReadFile(caPath); bytes.Equal(old, keys) {
		return nil
	}
	if err := writeRootFile(caPath, keys); err != nil {
		return err
	}
	h.logf("installed Rail's SSH CA in %s", caPath)
	return nil
}

// caKeys checks that body is OpenSSH public keys, one to a line, as
// TrustedUserCAKeys takes them, and returns them cleaned up.
func caKeys(body []byte) ([]byte, error) {
	var out bytes.Buffer
	for _, line := range strings.Split(string(body), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		f := strings.Fields(line)
		if len(f) < 2 || !keyBlobIs(f[1], f[0]) {
			return nil, fmt.Errorf("Rail sent something other than an SSH public key: %.40q", line)
		}
		out.WriteString(line + "\n")
	}
	if out.Len() == 0 {
		return nil, errors.New("Rail sent no key")
	}
	return out.Bytes(), nil
}

// keyBlobIs reports whether b64 is a public key blob of type typ: base64 of
// a string holding typ, then the key.
func keyBlobIs(b64, typ string) bool {
	blob, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(blob) < 4 {
		return false
	}
	n := binary.BigEndian.Uint32(blob)
	return uint64(n) < uint64(len(blob)-4) && string(blob[4:4+n]) == typ
}
