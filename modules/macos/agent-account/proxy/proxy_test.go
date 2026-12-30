package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"testing"
)

// syncBuffer is a log that the test reads while the handler may still write.
type syncBuffer struct {
	sync.Mutex
	bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.Lock()
	defer b.Unlock()
	return b.Buffer.Write(p)
}

func (b *syncBuffer) String() string {
	b.Lock()
	defer b.Unlock()
	return b.Buffer.String()
}

type fixture struct {
	*proxy
	url     string
	log     *syncBuffer
	site    *httptest.Server
	mu      sync.Mutex
	lookups int
	dialled []string
	addrs   []netip.Addr
}

// setup runs a proxy for example.com:443, whose name resolves to addrs and whose connections all end at a local TLS site.
func setup(t *testing.T, addrs ...string) *fixture {
	t.Helper()
	f := &fixture{log: &syncBuffer{}}
	for _, a := range addrs {
		f.addrs = append(f.addrs, netip.MustParseAddr(a))
	}
	f.site = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(w, r.Body)
		io.WriteString(w, "from the site")
	}))
	t.Cleanup(f.site.Close)
	p, err := newProxy([]string{"example.com:443"}, log.New(f.log, "", 0))
	if err != nil {
		t.Fatal(err)
	}
	p.lookup = func(context.Context, string) ([]netip.Addr, error) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.lookups++
		return f.addrs, nil
	}
	p.dial = func(ctx context.Context, a netip.AddrPort) (net.Conn, error) {
		f.mu.Lock()
		f.dialled = append(f.dialled, a.String())
		f.mu.Unlock()
		return net.Dial("tcp", f.site.Listener.Addr().String())
	}
	f.proxy = p
	server := httptest.NewServer(p)
	t.Cleanup(server.Close)
	f.url = server.URL
	return f
}

func (f *fixture) client() *http.Client {
	u, _ := url.Parse(f.url)
	c := f.site.Client()
	c.Transport.(*http.Transport).Proxy = http.ProxyURL(u)
	return c
}

// raw sends one request line and returns the status code and the open connection.
func (f *fixture) raw(t *testing.T, request string) (int, net.Conn, *bufio.Reader) {
	t.Helper()
	conn, err := net.Dial("tcp", strings.TrimPrefix(f.url, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	io.WriteString(conn, request)
	r := bufio.NewReader(conn)
	resp, err := http.ReadResponse(r, &http.Request{Method: http.MethodConnect})
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, conn, r
}

func TestListedHost(t *testing.T) {
	f := setup(t, "192.0.2.1")
	resp, err := f.client().Post("https://example.com/", "text/plain", strings.NewReader("sent, "))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if string(body) != "sent, from the site" {
		t.Errorf("body %q", body)
	}
	if f.lookups != 1 || len(f.dialled) != 1 || f.dialled[0] != "192.0.2.1:443" {
		t.Errorf("%d lookups, connected to %v: want one lookup and its address", f.lookups, f.dialled)
	}
	if f.log.String() != "" {
		t.Errorf("logged: %s", f.log)
	}
}

func TestUpperCaseName(t *testing.T) {
	f := setup(t, "192.0.2.1")
	if status, _, _ := f.raw(t, "CONNECT EXAMPLE.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"); status != 200 {
		t.Errorf("status %d", status)
	}
}

func TestRefusedTargets(t *testing.T) {
	for _, target := range []string{
		"example.org:443", "example.com:80", "example.com:4430", "www.example.com:443", "badexample.com:443",
		"example.com.evil.example:443", "example.com.:443", "*.example.com:443", "192.0.2.1:443", "[2001:db8::1]:443",
		"127.0.0.1:443", "3221225985:443", "0x7f.1:443", "localhost:443", "example.com",
	} {
		t.Run(target, func(t *testing.T) {
			f := setup(t, "192.0.2.1")
			// The Host header names a listed host: only the request line counts.
			status, _, _ := f.raw(t, "CONNECT "+target+" HTTP/1.1\r\nHost: example.com:443\r\nX-Secret: hush\r\n\r\n")
			if status != 403 && status != 400 {
				t.Errorf("status %d", status)
			}
			if status == 403 && !strings.Contains(f.log.String(), fmt.Sprintf("refused %q: not on the list", target)) {
				t.Errorf("log: %s", f.log)
			}
			if strings.Contains(f.log.String(), "hush") {
				t.Errorf("content logged: %s", f.log)
			}
			if f.lookups != 0 || len(f.dialled) != 0 {
				t.Errorf("%d lookups, connected to %v", f.lookups, f.dialled)
			}
		})
	}
}

func TestPlainHTTPRefused(t *testing.T) {
	for _, method := range []string{"GET", "POST"} {
		f := setup(t, "192.0.2.1")
		status, _, _ := f.raw(t, method+" http://example.com/hush?hush=1 HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n")
		if status != 405 || len(f.dialled) != 0 {
			t.Errorf("%s: status %d, connected to %v", method, status, f.dialled)
		}
		if got := f.log.String(); got != "refused \"example.com:80\": plain HTTP\n" {
			t.Errorf("%s: log %q", method, got)
		}
	}
}

func TestNotPublicAddressRefused(t *testing.T) {
	for _, addr := range []string{
		"127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.1.1", "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255",
		"::1", "::", "fe80::1", "fd00::1", "ff02::1", "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:a00:1::1",
	} {
		// Also beside a public address, whichever comes first.
		for _, addrs := range [][]string{{addr}, {"192.0.2.1", addr}, {addr, "192.0.2.1"}} {
			f := setup(t, addrs...)
			status, _, _ := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n")
			if status != 403 || len(f.dialled) != 0 {
				t.Errorf("%v: status %d, connected to %v", addrs, status, f.dialled)
			}
			if !strings.Contains(f.log.String(), `refused "example.com:443": resolves to an address that is not public`) {
				t.Errorf("%v: log %s", addrs, f.log)
			}
		}
	}
	if !allPublic([]netip.Addr{netip.MustParseAddr("2606:4700::1"), netip.MustParseAddr("192.0.2.1")}) {
		t.Error("public addresses refused")
	}
}

func TestNameNotResolved(t *testing.T) {
	f := setup(t)
	if status, _, _ := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"); status != 502 {
		t.Errorf("no address: status %d", status)
	}
	f.proxy.lookup = func(context.Context, string) ([]netip.Addr, error) { return nil, errors.New("no such host") }
	if status, _, _ := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"); status != 502 {
		t.Errorf("error: status %d", status)
	}
}

func TestNextAddressAndNone(t *testing.T) {
	f := setup(t, "2606:4700::1", "192.0.2.1")
	working := f.proxy.dial
	f.proxy.dial = func(ctx context.Context, a netip.AddrPort) (net.Conn, error) {
		if a.Addr().Is6() {
			return nil, errors.New("no route")
		}
		return working(ctx, a)
	}
	if status, _, _ := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"); status != 200 {
		t.Errorf("second address: status %d", status)
	}
	f.proxy.dial = func(context.Context, netip.AddrPort) (net.Conn, error) { return nil, errors.New("no route") }
	if status, _, _ := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"); status != 502 {
		t.Errorf("no address answers: status %d", status)
	}
}

func TestTunnelNeedsTLSForTheListedName(t *testing.T) {
	hello := func(name string) func(net.Conn) {
		return func(c net.Conn) { tls.Client(c, &tls.Config{ServerName: name, InsecureSkipVerify: true}).Handshake() }
	}
	for name, send := range map[string]func(net.Conn){
		"another name": hello("example.org"),
		"no name":      hello(""),
		"no TLS":       func(c net.Conn) { io.WriteString(c, "GET /hush HTTP/1.1\r\nHost: example.com\r\n\r\n") },
		"nothing":      func(c net.Conn) { c.(*net.TCPConn).CloseWrite() },
	} {
		t.Run(name, func(t *testing.T) {
			f := setup(t, "192.0.2.1")
			status, conn, r := f.raw(t, "CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n")
			if status != 200 {
				t.Fatalf("status %d", status)
			}
			send(conn)
			// Closed without a byte from the site; a reset counts as closed.
			if rest, _ := io.ReadAll(r); len(rest) != 0 {
				t.Errorf("got %q", rest)
			}
			if got := f.log.String(); got != "refused \"example.com:443\": no TLS for this name\n" {
				t.Errorf("log %q", got)
			}
		})
	}
}

func TestEncryptedHelloRefused(t *testing.T) {
	// ECHConfigList with one X25519, HKDF-SHA256, AES-128-GCM key and the public name example.com.
	key := bytes.Repeat([]byte{9}, 32)
	config := append([]byte{1, 0, 32, 0, 32}, key...)
	config = append(config, 0, 4, 0, 1, 0, 1, 0, 11)
	config = append(append(config, "example.com"...), 0, 0)
	list := append([]byte{0, byte(len(config) + 4), 0xfe, 0x0d, 0, byte(len(config))}, config...)
	for _, encrypted := range []bool{false, true} {
		ours, theirs := net.Pipe()
		c := &tls.Config{ServerName: "example.com", MinVersion: tls.VersionTLS13}
		if encrypted {
			c.ServerName, c.EncryptedClientHelloConfigList = "hidden.example", list
		}
		failed := make(chan error, 1)
		go func() { failed <- tls.Client(ours, c).Handshake() }()
		_, ok := readHello(theirs, "example.com")
		theirs.Close()
		err := <-failed
		if ok == encrypted {
			t.Errorf("encrypted %v: accepted %v (client: %v)", encrypted, ok, err)
		}
		ours.Close()
	}
}

func TestAllowedList(t *testing.T) {
	for _, bad := range []string{"", "example.com", "example.com:", "example.com:0", "example.com:65536", "*.example.com:443", ".example.com:443",
		"Example.com:443", "192.0.2.1:443", "[::1]:443", "localhost:443", "example.com.:443", "example.com:443 example.org:443"} {
		if _, err := newProxy([]string{"example.org:443", bad}, nil); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	if _, err := newProxy(nil, nil); err == nil {
		t.Error("empty list accepted")
	}
}
