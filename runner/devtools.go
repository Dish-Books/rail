package main

import (
	"bufio"
	"context"
	"net"
	"strconv"
	"time"
)

const (
	devtoolsPort = 9222
	dialTimeout  = 10 * time.Second
)

func (d *daemon) serveDevtools(s *session, m inMsg) {
	port := m.Port
	if port <= 0 || port > 65535 {
		port = devtoolsPort
	}
	ctx, cancel := context.WithCancel(s.ctx)

	g := &gitChan{s: s, ch: m.Ch, peer: "the browser", ctx: ctx, cancel: cancel, out: newFlow(0), notify: make(chan struct{}, 1)}
	s.register(m.Ch, g)

	go func() {
		conn, err := (&net.Dialer{Timeout: dialTimeout}).DialContext(ctx, "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
		if err != nil {
			s.unregister(g.ch, g)
			cancel()
			_ = s.sendJSON(closeMsg{T: "close", Ch: m.Ch, Error: "the browser is not listening: " + err.Error()})
			return
		}
		tcp := conn.(*net.TCPConn)
		g.conn = tcp
		go g.toLocal()
		go g.toRail(bufio.NewReader(tcp))
		<-ctx.Done()
		tcp.Close()
		s.unregister(g.ch, g)
	}()
}
