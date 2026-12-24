package api

import (
	"net"
	"sync"
)

const (
	maxConns      = 2048
	maxConnsPerIP = 64 // a Mac uses a handful; several can share an address
)

// LimitListener closes connections beyond maxConns, or maxConnsPerIP from one
// address, so strangers can't use up the hub's memory and file handles.
func LimitListener(l net.Listener) net.Listener {
	return &limitListener{Listener: l, perIP: map[string]int{}}
}

type limitListener struct {
	net.Listener
	mu    sync.Mutex
	total int
	perIP map[string]int
}

func (l *limitListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		ip := ipOf(c.RemoteAddr().String())
		l.mu.Lock()
		ok := l.total < maxConns && l.perIP[ip] < maxConnsPerIP
		if ok {
			l.total++
			l.perIP[ip]++
		}
		l.mu.Unlock()
		if ok {
			return &limitedConn{Conn: c, l: l, ip: ip}, nil
		}
		c.Close()
	}
}

type limitedConn struct {
	net.Conn
	l    *limitListener
	ip   string
	once sync.Once
}

func (c *limitedConn) Close() error {
	c.once.Do(func() {
		c.l.mu.Lock()
		defer c.l.mu.Unlock()
		c.l.total--
		if c.l.perIP[c.ip]--; c.l.perIP[c.ip] == 0 {
			delete(c.l.perIP, c.ip)
		}
	})
	return c.Conn.Close()
}
