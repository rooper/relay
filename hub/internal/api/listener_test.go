package api

import (
	"net"
	"testing"
	"time"
)

func TestOneAddressCannotUseUpTheHub(t *testing.T) {
	raw, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	l := LimitListener(raw)
	defer l.Close()
	accepted := make(chan net.Conn, maxConnsPerIP+2)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			accepted <- c
		}
	}()
	dial := func() net.Conn {
		c, err := net.Dial("tcp", raw.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	var first net.Conn
	for range maxConnsPerIP {
		dial()
		c := <-accepted
		defer c.Close()
		if first == nil {
			first = c
		}
	}
	extra := dial()
	_ = extra.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := extra.Read(make([]byte, 1)); err == nil {
		t.Fatal("the extra connection wasn't closed")
	}
	first.Close()
	first.Close() // counted once
	dial()
	select {
	case c := <-accepted:
		c.Close()
	case <-time.After(5 * time.Second):
		t.Fatal("a freed slot wasn't reused")
	}
}
