package main

import (
	"bufio"
	"cmp"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

var testKeys = keys{outside: "outside-password-1234", server: "server-password-1234"}

func basic(password string) string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte("opencode:"+password))
}

func wayInTo(t *testing.T, server *httptest.Server) (string, *syncBuffer) {
	t.Helper()
	out := &syncBuffer{}
	front := httptest.NewServer(newWayIn(netip.MustParseAddrPort(server.Listener.Addr().String()), testKeys, log.New(out, "", 0), time.Now))
	t.Cleanup(front.Close)
	return front.URL, out
}

func get(url string) (*http.Response, error) {
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("Authorization", basic(testKeys.outside))
	return http.DefaultClient.Do(req)
}

// opencode compares Origin with Host.
func TestWayInPassesRequestAndEvents(t *testing.T) {
	next := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "code.example" || r.Header.Get("Authorization") != basic(testKeys.server) || r.URL.String() != "/api/a%2Fb?q=1" {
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
	req.Header.Set("Authorization", basic(testKeys.outside))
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
	io.WriteString(conn, "GET /api/pty HTTP/1.1\r\nHost: x\r\nAuthorization: "+basic(testKeys.outside)+"\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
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
	resp, err := get(url)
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
	resp, err := get(url + "/?q=hush")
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
		req.Header.Set("Authorization", basic(testKeys.outside))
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

// A page in a sandboxed frame, of any site, must not get a shell; apps send no Origin.
func TestWayInRefusesSocketsFromUnknownSites(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer server.Close()
	url, _ := wayInTo(t, server)
	for origin, want := range map[string]int{"null": 403, "": 200} {
		req, _ := http.NewRequest("GET", url+"/api/pty", nil)
		req.Header = http.Header{"Authorization": {basic(testKeys.outside)}, "Connection": {"Upgrade"}, "Upgrade": {"websocket"}}
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Errorf("origin %q: %d", origin, resp.StatusCode)
		}
	}
}

// ReverseProxy copies trailers after ModifyResponse, announced or not.
func TestWayInDropsTrailers(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name := http.TrailerPrefix + "Set-Cookie"
		if r.URL.Path == "/announced" {
			name = "Set-Cookie"
			w.Header().Set("Trailer", name)
		}
		io.WriteString(w, "page")
		w.(http.Flusher).Flush()
		w.Header().Set(name, "planted=evil")
	}))
	defer server.Close()
	url, _ := wayInTo(t, server)
	for _, path := range []string{"/announced", "/sudden"} {
		resp, err := get(url + path)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || string(body) != "page" || len(resp.Trailer) != 0 {
			t.Errorf("%s: %q, %v, trailers %v", path, body, err, resp.Trailer)
		}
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
	outside, server := passwordFile(t, testKeys.outside), passwordFile(t, testKeys.server)
	for name, file := range map[string]string{
		"no marker":  filepath.Join(t.TempDir(), "missing"),
		"no clients": marker(t, "0\n", 0),
		"empty":      marker(t, "", 0),
		"too old":    marker(t, "1\n", 11*time.Minute),
		"no option":  "",
	} {
		logFile := filepath.Join(t.TempDir(), "log")
		if err := run([]string{"-log", logFile, "-server", "127.0.0.1:9", "-ready", file, "-password", outside, "-server-password", server, "-agent-group", anotherGroup(t, outside)}, me); err == nil {
			t.Errorf("%s: no error", name)
		}
		if got, _ := os.ReadFile(logFile); strings.Contains(string(got), "listening") {
			t.Errorf("%s: %s", name, got)
		}
	}
}

func TestWayInEndsWithFilterOrPassword(t *testing.T) {
	recheck = time.Millisecond
	defer func() { recheck = 30 * time.Second }()
	for what, change := range map[string]func(marker, outside string) error{
		"no filter":    func(marker, _ string) error { return os.Remove(marker) },
		"new password": func(_, outside string) error { return os.WriteFile(outside, []byte("another-password-1234"), 0o640) },
	} {
		outside, server := passwordFile(t, testKeys.outside), passwordFile(t, testKeys.server)
		file, logFile := marker(t, "1\n", 0), filepath.Join(t.TempDir(), "log")
		ended := make(chan error, 1)
		go func() {
			ended <- run([]string{"-log", logFile, "-server", "127.0.0.1:9", "-ready", file, "-password", outside, "-server-password", server, "-agent-group", anotherGroup(t, outside)}, me)
		}()
		for listening := false; !listening; {
			select {
			case err := <-ended:
				t.Fatal("ended before the change: ", err)
			default:
			}
			got, _ := os.ReadFile(logFile)
			listening = strings.Contains(string(got), "listening on 0.0.0.0:")
		}
		if err := change(file, outside); err != nil {
			t.Fatal(err)
		}
		if err := <-ended; err == nil {
			t.Errorf("%s: no error", what)
		}
	}
}

func groupOf(t *testing.T, file string) uint32 {
	t.Helper()
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	return info.Sys().(*syscall.Stat_t).Gid
}

func anotherGroup(t *testing.T, file string) string {
	t.Helper()
	return fmt.Sprint(groupOf(t, file) + 1)
}

func passwordFile(t *testing.T, content string) string {
	t.Helper()
	file := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(file, []byte(content+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	return file
}

// The agent can be the server, so nothing passes without the password, and that one never does.
func TestWayInKeepsPassword(t *testing.T) {
	asked := make(chan string, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var all strings.Builder
		r.Write(&all)
		asked <- all.String()
		w.Header().Add("Set-Cookie", "planted=evil; Domain=example")
	}))
	defer server.Close()
	url, out := wayInTo(t, server)
	ask := func(header http.Header) *http.Response {
		req, _ := http.NewRequest("GET", url, nil)
		req.Header = header
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp
	}
	signedIn := func(what string, resp *http.Response) {
		t.Helper()
		if resp.StatusCode != 200 {
			t.Fatalf("%s: %d", what, resp.StatusCode)
		}
		got := <-asked
		if !strings.Contains(got, basic(testKeys.server)) || strings.Contains(got, basic(testKeys.outside)) || strings.Contains(got, "Cookie") {
			t.Errorf("%s: the server got %s", what, got)
		}
	}

	resp := ask(http.Header{"Authorization": {basic(testKeys.outside)}, "Cookie": {"sso=secret"}})
	signedIn("password", resp)
	cookies := resp.Cookies()
	if len(cookies) != 1 || cookies[0].Name != "__Host-agent_way_in" || !cookies[0].HttpOnly || !cookies[0].Secure || cookies[0].Path != "/" || cookies[0].Domain != "" {
		t.Fatalf("cookies %v", resp.Header.Values("Set-Cookie"))
	}
	session := cookies[0].Name + "=" + cookies[0].Value
	resp = ask(http.Header{"Cookie": {"sso=secret; " + session}})
	signedIn("cookie", resp)
	if got := resp.Header.Values("Set-Cookie"); len(got) != 0 {
		t.Errorf("cookies %q", got)
	}
	// The web app may send an old password of its own.
	signedIn("cookie and wrong password", ask(http.Header{"Cookie": {session}, "Authorization": {basic("old")}}))

	now := time.Now()
	for name, header := range map[string]http.Header{
		"nothing":               {},
		"wrong":                 {"Authorization": {basic("wrong")}},
		"empty":                 {"Authorization": {basic("")}},
		"the server's password": {"Authorization": {basic(testKeys.server)}},
		"another user":          {"Authorization": {"Basic " + base64.StdEncoding.EncodeToString([]byte("x:"+testKeys.outside))}},
		"cookie changed":        {"Cookie": {strings.Replace(session, "=", "=9", 1)}},
		"cookie by the agent":   {"Cookie": {sessionCookie + "=" + keys{outside: testKeys.server}.session(now.Add(time.Hour))}},
		"cookie run out":        {"Cookie": {sessionCookie + "=" + testKeys.session(now.Add(-time.Second))}},
		"half a cookie":         {"Cookie": {sessionCookie + "=1"}},
		"ticket":                {"Upgrade": {"websocket"}, "Connection": {"Upgrade"}},
	} {
		resp := ask(header)
		if resp.StatusCode != 401 || resp.Header.Get("WWW-Authenticate") == "" || len(resp.Cookies()) != 0 {
			t.Errorf("%s: %d %v", name, resp.StatusCode, resp.Header)
		}
	}
	select {
	case got := <-asked:
		t.Errorf("reached the server: %s", got)
	default:
	}
	// A dialog on a request of the page's own would only disturb.
	if resp := ask(http.Header{"Sec-Fetch-Mode": {"cors"}}); resp.StatusCode != 401 || resp.Header.Get("WWW-Authenticate") != "" {
		t.Errorf("fetch: %d %v", resp.StatusCode, resp.Header)
	}
	if strings.Contains(out.String(), testKeys.outside) {
		t.Errorf("log %s", out)
	}
}

func TestWayInSaysWhyLoginFailed(t *testing.T) {
	out, clock := &syncBuffer{}, time.Unix(1e9, 0)
	handler := newWayIn(netip.MustParseAddrPort("127.0.0.1:9"), testKeys, log.New(out, "", 0), func() time.Time { return clock })
	answers := map[string]bool{}
	ask := func(authorization string) string {
		t.Helper()
		before := len(out.String())
		r, w := httptest.NewRequest("GET", "/", nil), httptest.NewRecorder()
		if authorization != "" {
			r.Header.Set("Authorization", authorization)
		}
		handler.ServeHTTP(w, r)
		if w.Code != 401 {
			t.Errorf("status %d", w.Code)
		}
		answers[fmt.Sprint(w.Header(), w.Body)] = true
		return out.String()[before:]
	}
	login := func(name, password string) string {
		return "Basic " + base64.StdEncoding.EncodeToString([]byte(name+":"+password))
	}
	const name, password, server = "login refused: wrong user name", "login refused: wrong password", "login refused: the password is the server's own, not the way in's"
	for _, c := range []struct{ authorization, want string }{
		{"", ""},
		{"Bearer hush", ""},
		{"Basic hush", ""},
		{login("Opencode", testKeys.outside), name + "\n"},
		{login("opencode", "hush"), password + "\n"},
		{login("opencode", testKeys.server), server + "\n"},
		// The same again within a minute.
		{login("x", "hush"), ""},
		{login("opencode", ""), ""},
		{login("opencode", testKeys.server), ""},
	} {
		if got := ask(c.authorization); got != c.want {
			t.Errorf("%q: logged %q, want %q", c.authorization, got, c.want)
		}
	}
	for range 1000 {
		ask(login("opencode", "hush"))
	}
	clock = clock.Add(time.Minute - 1)
	if got := ask(login("opencode", "hush")); got != "" {
		t.Errorf("within the minute: %q", got)
	}
	clock = clock.Add(1)
	if got := ask(login("opencode", "hush")); got != password+", 1002 more since the last such line\n" {
		t.Errorf("a minute later: %q", got)
	}
	if len(answers) != 1 {
		t.Errorf("the answers differ: %v", answers)
	}
}

func TestReadKeys(t *testing.T) {
	good, other := passwordFile(t, testKeys.outside), passwordFile(t, testKeys.server)
	agents := groupOf(t, good) + 1
	if got, err := readKeys(good, other, me, agents); err != nil || got != testKeys {
		t.Fatalf("%v, %v", got, err)
	}
	open, writable := passwordFile(t, testKeys.outside), passwordFile(t, testKeys.outside)
	if err := errors.Join(os.Chmod(open, 0o644), os.Chmod(writable, 0o660)); err != nil {
		t.Fatal(err)
	}
	for name, files := range map[string][2]string{
		"missing":          {filepath.Join(t.TempDir(), "x"), other},
		"no server's":      {good, filepath.Join(t.TempDir(), "x")},
		"empty":            {passwordFile(t, ""), other},
		"short":            {passwordFile(t, "short"), other},
		"two lines":        {passwordFile(t, testKeys.outside+"\nx"), other},
		"the same":         {good, good},
		"everyone reads":   {open, other},
		"its group writes": {writable, other},
	} {
		if _, err := readKeys(files[0], files[1], me, agents); err == nil || strings.Contains(err.Error(), testKeys.outside) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := readKeys(good, other, me+1, agents); err == nil {
		t.Error("another owner passes")
	}
	for _, group := range []uint32{groupOf(t, good), 0} {
		if _, err := readKeys(good, other, me, group); err == nil {
			t.Errorf("the agent's group %d passes", group)
		}
	}
}

// Interim answers pass ModifyResponse by.
func TestWayInDropsInterimAnswers(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Link", "<https://elsewhere.example>")
		w.Header().Set("Set-Cookie", "planted=evil")
		w.WriteHeader(http.StatusEarlyHints)
	}))
	defer server.Close()
	url, _ := wayInTo(t, server)
	conn, err := net.Dial("tcp", strings.TrimPrefix(url, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "GET / HTTP/1.1\r\nHost: x\r\nAuthorization: "+basic(testKeys.outside)+"\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("%v, %v", resp, err)
	}
	// ReverseProxy clears all headers after an interim answer.
	if cookies := resp.Cookies(); len(cookies) != 1 || cookies[0].Name != sessionCookie {
		t.Errorf("cookies %v", cookies)
	}
}
