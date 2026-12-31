package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	connectTimeout = 20 * time.Second
	// Encrypted Client Hello: the name in the clear is not the one asked for.
	extensionECH = 0xfe0d
)

var helloTimeout = 10 * time.Second

type proxy struct {
	allowed map[string]bool
	lookup  func(context.Context, string) ([]netip.Addr, error)
	dial    func(context.Context, netip.AddrPort) (net.Conn, error)
	log     *log.Logger
}

// The last label starts with a letter, so no IP address in any notation passes.
var entry = regexp.MustCompile(`^([a-z0-9-]+\.)+[a-z][a-z0-9-]*:([0-9]+)$`)

func newProxy(allowed []string, logger *log.Logger) (*proxy, error) {
	p := &proxy{allowed: map[string]bool{}, log: logger, dial: dialAddr}
	p.lookup = func(ctx context.Context, host string) ([]netip.Addr, error) {
		return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	}
	for _, a := range allowed {
		m := entry.FindStringSubmatch(a)
		if m == nil {
			return nil, fmt.Errorf("allowed host %q is not <name>:<port>", a)
		}
		if port, err := strconv.ParseUint(m[2], 10, 16); err != nil || port == 0 {
			return nil, fmt.Errorf("allowed host %q has no valid port", a)
		}
		p.allowed[a] = true
	}
	if len(p.allowed) == 0 {
		return nil, errors.New("no allowed host")
	}
	return p, nil
}

func dialAddr(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
	return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "tcp", addr.String())
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodConnect {
		target := r.Host
		if _, _, err := net.SplitHostPort(target); err != nil {
			target += ":80"
		}
		p.refuse(w, http.StatusMethodNotAllowed, target, "plain HTTP")
		return
	}
	target := strings.ToLower(r.RequestURI)
	if !p.allowed[target] {
		p.refuse(w, http.StatusForbidden, target, "not on the list")
		return
	}
	host, port, _ := strings.Cut(target, ":")
	ctx, cancel := context.WithTimeout(r.Context(), connectTimeout)
	defer cancel()
	addrs, err := p.lookup(ctx, host)
	if err != nil || len(addrs) == 0 {
		p.refuse(w, http.StatusBadGateway, target, "name not resolved")
		return
	}
	if !allPublic(addrs) {
		p.refuse(w, http.StatusForbidden, target, "resolves to an address that is not public")
		return
	}
	upstream := connect(ctx, p.dial, addrs, port)
	if upstream == nil {
		p.refuse(w, http.StatusBadGateway, target, "no connection")
		return
	}
	defer upstream.Close()

	client, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		p.log.Printf("failed %q: %v", target, err)
		return
	}
	defer client.Close()
	client.SetDeadline(time.Now().Add(helloTimeout))
	if _, err := io.WriteString(client, "HTTP/1.1 200 Connection established\r\n\r\n"); err != nil {
		return
	}
	// One address of a CDN serves many sites; the TLS name selects one, a Host header inside stays unseen.
	hello, ok := readHello(buffered, host)
	if !ok {
		p.log.Printf("refused %q: no TLS for this name", target)
		return
	}
	client.SetDeadline(time.Time{})
	if _, err := upstream.Write(hello); err != nil {
		return
	}
	done := make(chan struct{})
	go func() {
		pipe(upstream, buffered)
		close(done)
	}()
	pipe(client, upstream)
	<-done
}

func (p *proxy) refuse(w http.ResponseWriter, status int, target, why string) {
	p.log.Printf("refused %.260q: %s", target, why)
	http.Error(w, "agent-proxy: "+why, status)
}

func connect(ctx context.Context, dial func(context.Context, netip.AddrPort) (net.Conn, error), addrs []netip.Addr, port string) net.Conn {
	n, _ := strconv.ParseUint(port, 10, 16)
	for _, a := range addrs {
		if conn, err := dial(ctx, netip.AddrPortFrom(a.Unmap(), uint16(n))); err == nil {
			return conn
		}
	}
	return nil
}

var (
	notPublic = prefixes("0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
		"192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15", "224.0.0.0/3", "2001::/23", "2002::/16")
	global6 = netip.MustParsePrefix("2000::/3")
)

func prefixes(list ...string) (out []netip.Prefix) {
	for _, s := range list {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}

func allPublic(addrs []netip.Addr) bool {
	return !slices.ContainsFunc(addrs, func(a netip.Addr) bool {
		a = a.Unmap()
		return !a.Is4() && !global6.Contains(a) ||
			slices.ContainsFunc(notPublic, func(n netip.Prefix) bool { return n.Contains(a) })
	})
}

// helloConn lets crypto/tls read a ClientHello and drops its answer.
type helloConn struct {
	net.Conn
	io.Reader
}

func (c helloConn) Read(p []byte) (int, error)  { return c.Reader.Read(p) }
func (c helloConn) Write(p []byte) (int, error) { return len(p), nil }

// readHello returns the bytes it took, and whether they open TLS for host.
func readHello(r io.Reader, host string) ([]byte, bool) {
	var taken bytes.Buffer
	ok := false
	stop := errors.New("only the hello is wanted")
	config := &tls.Config{GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
		ok = strings.EqualFold(h.ServerName, host) && !slices.Contains(h.Extensions, extensionECH)
		return nil, stop
	}}
	_ = tls.Server(helloConn{Reader: io.TeeReader(r, &taken)}, config).Handshake()
	return taken.Bytes(), ok
}

// pipe copies until src ends and passes the end on, so the other direction can finish.
func pipe(dst net.Conn, src io.Reader) {
	_, err := io.Copy(dst, src)
	if half, ok := dst.(interface{ CloseWrite() error }); ok && err == nil {
		half.CloseWrite()
		return
	}
	dst.Close()
}
