package main

import (
	"bufio"
	"cmp"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func wayInTo(t *testing.T, server *httptest.Server) (string, *syncBuffer) {
	t.Helper()
	out := &syncBuffer{}
	front := httptest.NewServer(newWayIn(netip.MustParseAddrPort(server.Listener.Addr().String()), log.New(out, "", 0)))
	t.Cleanup(front.Close)
	return front.URL, out
}

// opencode compares Origin with Host, and signs in by cookie or header.
func TestWayInPassesRequestAndEvents(t *testing.T) {
	next := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "code.example" || r.Header.Get("Authorization") != "Basic x" || r.URL.String() != "/api/a%2Fb?q=1" {
			t.Errorf("got %s %s %v", r.Host, r.URL, r.Header)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, "data: 1\n\n")
		w.(http.Flusher).Flush()
		// The second event leaves only once the client has the first.
		<-next
		io.WriteString(w, "data: 2\n\n")
	}))
	defer server.Close()
	url, out := wayInTo(t, server)
	req, _ := http.NewRequest("GET", url+"/api/a%2Fb?q=1", nil)
	req.Host = "code.example"
	req.Header.Set("Authorization", "Basic x")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	first := make([]byte, len("data: 1\n\n"))
	if _, err := io.ReadFull(resp.Body, first); err != nil || string(first) != "data: 1\n\n" {
		t.Fatalf("first event %q, %v", first, err)
	}
	close(next)
	if rest, err := io.ReadAll(resp.Body); err != nil || string(rest) != "data: 2\n\n" {
		t.Errorf("second event %q, %v", rest, err)
	}
	if out.String() != "" {
		t.Errorf("logged: %s", out)
	}
}

func TestWayInCarriesWebSockets(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Upgrade") != "websocket" {
			t.Errorf("no upgrade: %v", r.Header)
		}
		conn, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		line, _ := rw.ReadString('\n')
		io.WriteString(conn, "echo "+line)
	}))
	defer server.Close()
	url, _ := wayInTo(t, server)
	conn, err := net.Dial("tcp", strings.TrimPrefix(url, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "GET /api/pty HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
	reader := bufio.NewReader(conn)
	resp, err := http.ReadResponse(reader, nil)
	if err != nil || resp.StatusCode != 101 {
		t.Fatalf("%v, %v", resp, err)
	}
	io.WriteString(conn, "hello\n")
	if got, err := reader.ReadString('\n'); got != "echo hello\n" {
		t.Errorf("%q, %v", got, err)
	}
}

// The agent writes the pages: its own policy may stay, but never stands alone.
func TestWayInAddsPolicy(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Security-Policy", "connect-src *")
		w.Header().Add("Content-Security-Policy", "img-src 'none'; Report-URI https://elsewhere.example")
		w.Header().Set("Alt-Svc", `h3="elsewhere.example:443"`)
		w.Header().Set("Clear-Site-Data", `"cookies"`)
		for _, name := range elsewhere {
			w.Header().Set(name, "https://elsewhere.example")
		}
	}))
	defer server.Close()
	url, _ := wayInTo(t, server)
	resp, err := http.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if got := resp.Header.Values("Content-Security-Policy"); len(got) != 2 || got[0] != "connect-src *" || got[1] != samePageOnly {
		t.Errorf("policies %q", got)
	}
	for _, name := range append(elsewhere, "Alt-Svc", "Clear-Site-Data") {
		if got := resp.Header.Get(name); got != "" {
			t.Errorf("%s: %s", name, got)
		}
	}
}

func TestWayInServerDown(t *testing.T) {
	server := httptest.NewServer(nil)
	url, out := wayInTo(t, server)
	server.Close()
	resp, err := http.Get(url + "/?q=hush")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 502 || !strings.Contains(out.String(), "opencode: ") || strings.Contains(out.String(), "hush") {
		t.Errorf("status %d, log %s", resp.StatusCode, out)
	}
}

func TestWayInRefuses(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	defer server.Close()
	url, out := wayInTo(t, server)
	for _, c := range []struct {
		path, header, value string
		want                int
		method              string
	}{
		{"/", "", "", 200, ""},
		{"/", "Origin", "https://code.example", 200, ""},
		{"/", "Origin", "null", 200, "GET"},
		{"/", "Origin", "null", 200, "HEAD"},
		{"/api/shell", "Origin", "null", 403, "POST"},
		{"/api/session", "Origin", "null", 403, "DELETE"},
		{"/", "Origin", "oc://renderer", 200, ""},
		{"/", "Origin", "https://app.opencode.ai", 403, ""},
		{"/", "Origin", "http://localhost:3000", 403, ""},
		{"/", "Origin", "https://code.example:8443", 403, ""},
		{"/sw.js", "Service-Worker", "script", 403, ""},
		{"/?auth_token=hush", "", "", 403, ""},
	} {
		req, _ := http.NewRequest(cmp.Or(c.method, "POST"), url+c.path, nil)
		req.Host = "code.example"
		if c.header != "" {
			req.Header.Set(c.header, c.value)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != c.want {
			t.Errorf("%s %s %s: %d", c.path, c.header, c.value, resp.StatusCode)
		}
	}
	if strings.Contains(out.String(), "hush") {
		t.Errorf("log %s", out)
	}
}

func marker(t *testing.T, content string, age time.Duration) string {
	t.Helper()
	file := filepath.Join(t.TempDir(), "pf.loaded")
	then := time.Now().Add(-age)
	if err := errors.Join(os.WriteFile(file, []byte(content), 0o644), os.Chtimes(file, then, then)); err != nil {
		t.Fatal(err)
	}
	return file
}

// The port stays shut while pf does not limit it.
func TestWayInNeedsFilter(t *testing.T) {
	for name, file := range map[string]string{
		"no marker":  filepath.Join(t.TempDir(), "missing"),
		"no clients": marker(t, "0\n", 0),
		"empty":      marker(t, "", 0),
		"too old":    marker(t, "1\n", 11*time.Minute),
		"no option":  "",
	} {
		logFile := filepath.Join(t.TempDir(), "log")
		if err := run([]string{"-log", logFile, "-server", "127.0.0.1:9", "-ready", file}, me); err == nil {
			t.Errorf("%s: no error", name)
		}
		if got, _ := os.ReadFile(logFile); strings.Contains(string(got), "listening") {
			t.Errorf("%s: %s", name, got)
		}
	}
}

func TestWayInEndsWithFilter(t *testing.T) {
	recheck = time.Millisecond
	defer func() { recheck = 30 * time.Second }()
	file, logFile := marker(t, "1\n", 0), filepath.Join(t.TempDir(), "log")
	ended := make(chan error, 1)
	go func() { ended <- run([]string{"-log", logFile, "-server", "127.0.0.1:9", "-ready", file}, me) }()
	for listening := false; !listening; {
		select {
		case err := <-ended:
			t.Fatal("ended before the change: ", err)
		default:
		}
		got, _ := os.ReadFile(logFile)
		listening = strings.Contains(string(got), "listening on 0.0.0.0:")
	}
	os.Remove(file)
	if err := <-ended; err == nil {
		t.Error("no error")
	}
}

// A sign-on in front of sibling sites sets its cookie on the parent domain, so the browser sends it here too.
func TestWayInPassesOnlyOwnCookies(t *testing.T) {
	for _, upgrade := range []string{"", "Connection: Upgrade\r\nUpgrade: websocket\r\n"} {
		asked := make(chan []string, 1)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			asked <- r.Header.Values("Cookie")
			conn, _, err := http.NewResponseController(w).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			cookies := "Set-Cookie: opencode_session=1.a; Max-Age=60; Path=/; HttpOnly; SameSite=Lax\r\n" +
				"Set-Cookie: opencode_session_8443=2.b\r\n" +
				"Set-Cookie: opencode_session=evil; Domain=example\r\n" +
				"Set-Cookie: opencode_session=3.c; Domain=example; Domain=\r\n" +
				"Set-Cookie: sso=evil\r\n" +
				"Set-Cookie: opencode_session_x=evil\r\n"
			status := "200 OK"
			if upgrade != "" {
				status = "101 Switching Protocols"
			}
			io.WriteString(conn, "HTTP/1.1 103 Early Hints\r\nSet-Cookie: early=evil\r\nLink: <https://elsewhere.example>\r\n\r\n"+
				"HTTP/1.1 "+status+"\r\n"+upgrade+cookies+"\r\n")
		}))
		defer server.Close()
		url, _ := wayInTo(t, server)
		conn, err := net.Dial("tcp", strings.TrimPrefix(url, "http://"))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		io.WriteString(conn, "GET /api/pty HTTP/1.1\r\nHost: x\r\n"+upgrade+
			"Cookie: sso=secret; opencode_session=1.a; opencode_session_8443=2.b; xopencode_session=secret\r\nCookie: opencode_session_x=secret\r\n\r\n")
		if got := <-asked; !slices.Equal(got, []string{"opencode_session=1.a; opencode_session_8443=2.b"}) {
			t.Errorf("%q: passed on %q", upgrade, got)
		}
		resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
		if err != nil {
			t.Fatal(err)
		}
		if resp.StatusCode == http.StatusEarlyHints {
			t.Errorf("%q: interim answer passed on: %v", upgrade, resp.Header)
			continue
		}
		want := []string{"opencode_session=1.a; Path=/; Max-Age=60; HttpOnly; SameSite=Lax", "opencode_session_8443=2.b", "opencode_session=3.c"}
		if got := resp.Header.Values("Set-Cookie"); !slices.Equal(got, want) {
			t.Errorf("%q: cookies %q", upgrade, got)
		}
	}
}
