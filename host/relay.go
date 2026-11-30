package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// relay is a sandbox's RAIL_SANDBOX_UNIX_SOCKET: a unix socket only its user
// may connect to, on which rail-host takes the runner's WebSocket upgrade and
// carries it to Rail's sandbox socket, adding the host's token and its
// Cloudflare Access headers. After the upgrade it passes bytes both ways as
// they are, so Rail and the runner speak to each other as if dialed directly.
type relay struct {
	path string
	ln   net.Listener
}

// listenRelay serves s's relay socket.
func (h *Host) listenRelay(s *Sandbox) (*relay, error) {
	path := h.dir("relay", s.ID+".sock")
	_ = os.Remove(path)
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	// Connecting takes write permission on the socket, so it is the user's
	// alone.
	err = os.Chmod(path, 0o600)
	if err == nil {
		err = lchown(path, s.User.UID, staffGID)
	}
	if err != nil {
		ln.Close()
		return nil, err
	}
	rl := &relay{path: path, ln: ln}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go h.relayConn(c)
		}
	}()
	return rl, nil
}

func (rl *relay) close() {
	rl.ln.Close()
	_ = os.Remove(rl.path)
}

// The CAs rail-host trusts for Rail; nil for the system's. Tests set it.
var railRoots *x509.CertPool

const badRequest = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
const badGateway = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

func (h *Host) relayConn(c net.Conn) {
	defer c.Close()
	br := bufio.NewReader(c)
	_ = c.SetReadDeadline(time.Now().Add(30 * time.Second))
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	_ = c.SetReadDeadline(time.Time{})
	if req.Method != http.MethodGet || !headerHas(req.Header, "Upgrade", "websocket") {
		io.WriteString(c, badRequest)
		return
	}

	cfg := h.config()
	up, _ := url.Parse(cfg.URL)
	for k := range req.Header {
		lk := strings.ToLower(k)
		if strings.HasPrefix(lk, "cf-") || strings.HasPrefix(lk, "x-forwarded-") || lk == "x-rail-host-token" {
			req.Header.Del(k)
		}
	}
	setAuth(cfg, req.Header)
	// Whatever path the runner asked for, the relay reaches only the sandbox
	// socket: the host's token must never open its control socket.
	req.URL = &url.URL{Path: up.Path}
	req.RequestURI = ""
	req.Host = up.Host

	ctx, cancel := context.WithTimeout(h.ctx, 30*time.Second)
	uc, err := dialRail(ctx, up)
	cancel()
	if err != nil {
		h.logf("relay: %v", err)
		io.WriteString(c, badGateway)
		return
	}
	defer uc.Close()
	// A write that fails shows as the copies ending.
	_ = req.Write(uc)
	done := make(chan struct{}, 2)
	go func() {
		io.Copy(uc, br)
		done <- struct{}{}
	}()
	go func() {
		io.Copy(c, uc)
		done <- struct{}{}
	}()
	// Either side going ends both.
	<-done
}

// setAuth adds what Rail and Cloudflare ask of the host to hdr.
func setAuth(cfg *Config, hdr http.Header) {
	hdr.Set("X-Rail-Host-Token", cfg.HostToken)
	if cfg.AccessClientID != "" {
		hdr.Set("CF-Access-Client-Id", cfg.AccessClientID)
		hdr.Set("CF-Access-Client-Secret", cfg.AccessClientSecret)
	}
}

func dialRail(ctx context.Context, u *url.URL) (net.Conn, error) {
	addr := u.Host
	if u.Port() == "" {
		if u.Scheme == "wss" {
			addr += ":443"
		} else {
			addr += ":80"
		}
	}
	if u.Scheme == "wss" {
		d := &tls.Dialer{Config: &tls.Config{ServerName: u.Hostname(), RootCAs: railRoots, NextProtos: []string{"http/1.1"}}}
		return d.DialContext(ctx, "tcp", addr)
	}
	var d net.Dialer
	return d.DialContext(ctx, "tcp", addr)
}

// headerHas reports whether any of hdr's key values lists token.
func headerHas(hdr http.Header, key, token string) bool {
	for _, v := range hdr.Values(key) {
		for _, t := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), token) {
				return true
			}
		}
	}
	return false
}
