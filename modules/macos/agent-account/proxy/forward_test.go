package main

import (
	"bufio"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func targetFile(t *testing.T, content string) string {
	t.Helper()
	file := filepath.Join(t.TempDir(), "model-server")
	if err := os.WriteFile(file, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return file
}

var me = uint32(os.Getuid())

func TestReadTarget(t *testing.T) {
	for content, want := range map[string]string{
		"192.0.2.7:11434\n":          "192.0.2.7:11434",
		"[2001:db8::7]:80":           "[2001:db8::7]:80",
		"[::ffff:192.0.2.7]:11434\n": "192.0.2.7:11434",
	} {
		if got, err := readTarget(targetFile(t, content), me); err != nil || got.String() != want {
			t.Errorf("%q: %v, %v", content, got, err)
		}
	}
	for _, content := range []string{"", "\n", "192.0.2.7", "192.0.2.7:", "192.0.2.7:0", "192.0.2.7:65536", "host.example:80", ":80", "http://192.0.2.7:80",
		"192.0.2.7:80\n192.0.2.8:80\n", "192.0.2.7:80 192.0.2.8:80", "192.0.2.0/24:80", "127.0.0.1:11434", "[::1]:11434", "[::ffff:127.0.0.1]:11434",
		"0.0.0.0:80", "[::]:80", "169.254.1.1:80", "224.0.0.1:80", "[fe80::1%en0]:80", "[2001:db8::7%en0]:80"} {
		if got, err := readTarget(targetFile(t, content), me); err == nil {
			t.Errorf("%q accepted as %v", content, got)
		}
	}
}

func TestIsOwn(t *testing.T) {
	own := []net.Addr{
		&net.IPNet{IP: net.ParseIP("192.0.2.5"), Mask: net.CIDRMask(24, 32)},
		&net.IPNet{IP: net.ParseIP("2001:db8::5"), Mask: net.CIDRMask(64, 128)},
	}
	for addr, want := range map[string]bool{"192.0.2.5": true, "2001:db8::5": true, "192.0.2.7": false, "2001:db8::7": false} {
		if got := isOwn(netip.MustParseAddr(addr), own); got != want {
			t.Errorf("%s: %v", addr, got)
		}
	}
}

func TestTargetFileMustBeSafe(t *testing.T) {
	good := "192.0.2.7:80\n"
	if _, err := readTarget(filepath.Join(t.TempDir(), "missing"), me); err == nil {
		t.Error("missing file accepted")
	}
	if _, err := readTarget(targetFile(t, good), me+1); err == nil {
		t.Error("another owner accepted")
	}
	file := targetFile(t, good)
	os.Chmod(file, 0o664)
	if _, err := readTarget(file, me); err == nil {
		t.Error("file writable by the group accepted")
	}
	file = targetFile(t, good)
	os.Chmod(filepath.Dir(file), 0o777)
	if _, err := readTarget(file, me); err == nil {
		t.Error("directory writable by others accepted")
	}
}

// A bad target ends the program before it listens, with the reason in the log.
func TestRunWithoutTarget(t *testing.T) {
	logFile := filepath.Join(t.TempDir(), "log")
	for content, reason := range map[string]string{"nonsense": "must hold exactly one <ip>:<port>", "127.0.0.1:80": "address of another machine"} {
		if err := run([]string{"-port", "0", "-log", logFile, "-target", targetFile(t, content), "/v1/models"}, me); err == nil {
			t.Errorf("%q: no error", content)
		}
		got, _ := os.ReadFile(logFile)
		if !strings.Contains(string(got), reason) || strings.Contains(string(got), "listening") {
			t.Errorf("%q: log %s", content, got)
		}
	}
}

// A running forward ends once its file no longer passes.
func TestRunEndsWhenTargetChanges(t *testing.T) {
	recheck = time.Millisecond
	defer func() { recheck = 30 * time.Second }()
	for name, change := range map[string]func(string) error{
		"removed":       os.Remove,
		"another":       func(f string) error { return os.WriteFile(f, []byte("192.0.2.8:80"), 0o644) },
		"emptied":       func(f string) error { return os.Truncate(f, 0) },
		"open to group": func(f string) error { return os.Chmod(f, 0o664) },
	} {
		file := targetFile(t, "192.0.2.7:80")
		logFile := filepath.Join(t.TempDir(), "log")
		ended := make(chan error, 1)
		go func() { ended <- run([]string{"-log", logFile, "-target", file, "/v1/models"}, me) }()
		for listening := false; !listening; {
			select {
			case err := <-ended:
				t.Fatalf("%s: ended before the change: %v", name, err)
			default:
			}
			got, _ := os.ReadFile(logFile)
			listening = strings.Contains(string(got), "listening on ")
		}
		if err := change(file); err != nil {
			t.Fatal(err)
		}
		if err := <-ended; err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

// forwardTo runs a forward whose connections end at the given test server.
func forwardTo(t *testing.T, server *httptest.Server) (string, *syncBuffer) {
	t.Helper()
	out := &syncBuffer{}
	// The test server is on loopback, which readTarget refuses.
	h := forward(netip.MustParseAddrPort(server.Listener.Addr().String()), []string{"/v1/models", "/v1/chat/completions"}, log.New(out, "", 0))
	front := httptest.NewServer(h)
	t.Cleanup(front.Close)
	return front.URL, out
}

func TestForwardStreams(t *testing.T) {
	next := make(chan struct{})
	model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/x-ndjson")
		io.WriteString(w, string(body)+" one\n")
		w.(http.Flusher).Flush()
		// The second part leaves only once the client has the first.
		<-next
		io.WriteString(w, "two\n")
	}))
	defer model.Close()
	url, out := forwardTo(t, model)
	resp, err := http.Post(url+"/v1/chat/completions", "application/json", strings.NewReader("prompt"))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	first := make([]byte, len("prompt one\n"))
	if _, err := io.ReadFull(resp.Body, first); err != nil || string(first) != "prompt one\n" {
		t.Fatalf("first part %q, %v", first, err)
	}
	close(next)
	if rest, err := io.ReadAll(resp.Body); err != nil || string(rest) != "two\n" {
		t.Errorf("second part %q, %v; log %s", rest, err, out)
	}
	if out.String() != "" {
		t.Errorf("logged: %s", out)
	}
}

func TestForwardRefusesOtherPaths(t *testing.T) {
	model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("reached the model server: %s", r.URL)
	}))
	defer model.Close()
	url, out := forwardTo(t, model)
	for _, path := range []string{"/", "/api/pull", "/api/push", "/v1/models/", "/v1/models/x", "//v1/models", "/v1/../api/push", "/v1%2fmodels", "/V1/models"} {
		resp, err := http.Get(url + path + "?q=hush")
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != 403 {
			t.Errorf("%s: status %d", path, resp.StatusCode)
		}
	}
	if got := out.String(); !strings.Contains(got, `refused path "/api/push"`) || strings.Contains(got, "hush") {
		t.Errorf("log %s", got)
	}
}

// A 101 would turn the connection into a tunnel past the path list.
func TestForwardNeverSwitchesProtocols(t *testing.T) {
	for name, header := range map[string]string{"with Upgrade": "Connection: Upgrade\r\nUpgrade: x\r\n", "without Upgrade": "Connection: Upgrade\r\n"} {
		asked, later := make(chan string, 1), make(chan string, 1)
		model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			asked <- r.Header.Get("Upgrade") + r.Header.Get("Connection")
			conn, rw, err := http.NewResponseController(w).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\n"+header+"\r\n")
			// Reached only when the forward leaves the connection open.
			conn.SetReadDeadline(time.Now().Add(10 * time.Second))
			rest, err := io.ReadAll(rw)
			if err != nil {
				t.Errorf("%s: connection not closed: %v", name, err)
			}
			later <- string(rest)
		}))
		defer model.Close()
		url, _ := forwardTo(t, model)
		conn, err := net.Dial("tcp", strings.TrimPrefix(url, "http://"))
		if err != nil {
			t.Fatal(err)
		}
		io.WriteString(conn, "GET /v1/models HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: x\r\n\r\n")
		resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
		if err != nil {
			t.Fatal(err)
		}
		io.WriteString(conn, "POST /api/pull HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n")
		conn.Close()
		if resp.StatusCode != 502 {
			t.Errorf("%s: status %d", name, resp.StatusCode)
		}
		if got := <-asked; got != "" {
			t.Errorf("%s: passed on %q", name, got)
		}
		if got := <-later; got != "" {
			t.Errorf("%s: second request reached the model server: %q", name, got)
		}
	}
}

func TestForwardModelServerDown(t *testing.T) {
	model := httptest.NewServer(nil)
	url, out := forwardTo(t, model)
	model.Close()
	resp, err := http.Get(url + "/v1/models")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 502 || !strings.Contains(out.String(), "model server: ") {
		t.Errorf("status %d, log %s", resp.StatusCode, out)
	}
}
