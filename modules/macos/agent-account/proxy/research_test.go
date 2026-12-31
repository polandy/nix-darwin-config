package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

// web is a research service whose names all lead to one local site.
type web struct {
	*research
	t       *testing.T
	log     *syncBuffer
	mu      sync.Mutex
	addrs   map[string][]string // instead of 8.8.8.8
	lookups []string
	dialled []string
	asked   []*http.Request
	public  map[string][]string // the listed names, seen from outside
	publics int
	clock   time.Time
}

func ownedFile(t *testing.T, content string) string {
	t.Helper()
	file := filepath.Join(t.TempDir(), "file")
	if err := errors.Join(os.Chmod(filepath.Dir(file), 0o755), os.WriteFile(file, []byte(content), 0o644)); err != nil {
		t.Fatal(err)
	}
	return file
}

func newWeb(t *testing.T, site http.HandlerFunc) *web {
	t.Helper()
	w := &web{t: t, log: &syncBuffer{}, addrs: map[string][]string{}, public: map[string][]string{"home.example": {"7.7.7.7"}}, clock: time.Unix(1e9, 0)}
	server := httptest.NewServer(http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
		w.mu.Lock()
		w.asked = append(w.asked, r)
		w.mu.Unlock()
		site(rw, r)
	}))
	t.Cleanup(server.Close)
	w.research = newResearch(ownedFile(t, "home.example # ours\n9.9.9.0/24\n"), ownedFile(t, "192.0.2.7:8080\n"), me, x509.NewCertPool(), log.New(w.log, "", 0))
	w.now = func() time.Time { return w.clock }
	w.own = func() ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.ParseIP("2a00:1:2:3::5"), Mask: net.CIDRMask(64, 128)}, &net.IPNet{IP: net.ParseIP("5.5.5.5"), Mask: net.CIDRMask(24, 32)}}, nil
	}
	w.publicly = func(_ context.Context, name string) (out []netip.Addr, err error) {
		w.publics++
		for _, a := range w.public[name] {
			addr, err := netip.ParseAddr(a)
			if err != nil {
				return nil, err
			}
			out = append(out, addr)
		}
		return out, nil
	}
	w.lookup = func(_ context.Context, host string) (out []netip.Addr, err error) {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.lookups = append(w.lookups, host)
		list, ok := w.addrs[host]
		if !ok {
			list = []string{"8.8.8.8"}
		}
		for _, a := range list {
			out = append(out, netip.MustParseAddr(a))
		}
		return out, nil
	}
	w.dial = func(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
		w.mu.Lock()
		w.dialled = append(w.dialled, addr.String())
		w.mu.Unlock()
		return (&net.Dialer{}).DialContext(ctx, "tcp", server.Listener.Addr().String())
	}
	return w
}

// tool calls a tool the way opencode does.
func (w *web) tool(name string, arguments object) (text string, failed bool) {
	w.t.Helper()
	params, _ := json.Marshal(object{"name": name, "arguments": arguments})
	status, answer := w.post(fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":%s}`, params))
	var got struct {
		Error  struct{ Message string }
		Result struct {
			Content []struct{ Text string }
			IsError bool
		}
	}
	if err := json.Unmarshal([]byte(answer), &got); err != nil || status != 200 {
		w.t.Fatalf("%d %q: %v", status, answer, err)
	}
	if got.Error.Message != "" {
		return got.Error.Message, true
	}
	return got.Result.Content[0].Text, got.Result.IsError
}

func (w *web) post(body string) (int, string) {
	r := httptest.NewRequest("POST", "/mcp", strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	w.ServeHTTP(rec, r)
	return rec.Code, rec.Body.String()
}

func plain(text string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		io.WriteString(w, text)
	}
}

func TestReadAsksOnlyForThePage(t *testing.T) {
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Set-Cookie", "a=b")
		if r.URL.Path == "/" {
			http.Redirect(w, r, "http://other.example/next?x=1", http.StatusTemporaryRedirect)
			return
		}
		plain("hello")(w, r)
	})
	text, failed := w.tool("read", object{"url": "http://Docs.Example./#part"})
	if failed || !strings.Contains(text, "\nhello\n") || !strings.HasPrefix(text, "Untrusted page, between") || !strings.Contains(text, ">\nhttp://other.example/next?x=1\n\nhello\n<") {
		t.Fatalf("%v %s", failed, text)
	}
	w.tool("read", object{"url": "http://docs.example/again"})
	for _, r := range w.asked {
		for name := range r.Header {
			if !slices.Contains([]string{"User-Agent", "Accept-Encoding", "Connection"}, name) {
				t.Errorf("%s: header %s: %s", r.URL, name, r.Header.Get(name))
			}
		}
		if r.Method != "GET" || r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
			t.Errorf("%s %s with %d bytes", r.Method, r.URL, r.ContentLength)
		}
	}
	if want := []string{"docs.example", "other.example", "docs.example"}; !slices.Equal(w.lookups, want) {
		t.Errorf("lookups %q", w.lookups)
	}
	for _, extra := range []string{"method", "body", "headers", "cookies"} {
		if text, failed := w.tool("read", object{"url": "http://docs.example/", extra: "x"}); !failed {
			t.Errorf("%s accepted: %s", extra, text)
		}
	}
	if len(w.asked) != 3 {
		t.Errorf("%d requests", len(w.asked))
	}
}

func TestReadRefusesAddresses(t *testing.T) {
	refused := []string{
		"ftp://docs.example/", "file:///etc/passwd", "docs.example", "//docs.example/", "gopher://docs.example/", "http:docs.example", "",
		"http://user@docs.example/", "http://user:pw@docs.example/", "http://@docs.example/",
		"http://docs.example:8080/", "http://docs.example:443/", "https://docs.example:80/", "http://docs.example:0/",
		"http://127.0.0.1/", "http://2130706433/", "http://0x7f.1/", "http://127.1/", "http://[::1]/", "http://[::ffff:127.0.0.1]/", "http://8.8.8.8/",
		"http://localhost/", "http://router/", "http:///x", "http://1.2.3.4./",
		"http://home.example/", "http://HOME.example./", "http://a.b.home.example/", "http://h%6fme.example/", "http://ｈome.example/", "http://home。example/",
		"http://docs.example/" + strings.Repeat("x", maxAddress),
	}
	w := newWeb(t, plain("reached"))
	for _, address := range refused {
		w.clock = w.clock.Add(time.Minute)
		if text, failed := w.tool("read", object{"url": address}); !failed {
			t.Errorf("%.60s: %s", address, text)
		}
	}
	if len(w.lookups)+len(w.dialled) != 0 {
		t.Errorf("looked up %q, dialled %q", w.lookups, w.dialled)
	}
	w.clock = w.clock.Add(time.Minute)
	if text, _ := w.tool("read", object{"url": "ftp://docs.example/"}); text != "only http and https" {
		t.Errorf("ftp: %s", text)
	}
	target := ""
	w = newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			w.Header().Set("Location", target)
			w.WriteHeader(http.StatusFound)
			return
		}
		io.WriteString(w, "reached")
	})
	for _, target = range refused {
		// As a redirect these two stay on the site, or are none.
		if target == "docs.example" || target == "" || target == "//docs.example/" {
			continue
		}
		w.clock = w.clock.Add(time.Minute)
		if text, failed := w.tool("read", object{"url": "http://docs.example/start"}); !failed {
			t.Errorf("redirect to %.60s: %s", target, text)
		}
	}
	if slices.ContainsFunc(w.lookups, func(name string) bool { return name != "docs.example" }) {
		t.Errorf("looked up %q", w.lookups)
	}
}

func TestReadRefusesWhereNamesLead(t *testing.T) {
	for _, addr := range []string{
		"127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "100.127.255.254", "0.0.0.0", "192.0.0.1", "192.0.2.1", "192.88.99.1",
		"198.18.0.1", "198.51.100.1", "203.0.113.1", "224.0.0.1", "239.1.1.1", "240.0.0.1", "255.255.255.255",
		"::", "::1", "fe80::1", "fec0::1", "fc00::1", "fd12::1", "ff02::1", "::ffff:10.0.0.1", "::ffff:127.0.0.1", "::10.0.0.1", "64:ff9b::10.0.0.1", "64:ff9b:1::1", "100::1",
		"2001::1", "2001:db8::1", "2002:a00:1::1", "3fff::1", "5f00::1",
		// The home: its own networks and the listed one.
		"2a00:1:2:3::9", "2a00:1:2:ffff::9", "5.5.5.6", "9.9.9.9", "::ffff:9.9.9.9",
	} {
		w := newWeb(t, plain("reached"))
		w.addrs["evil.example"] = []string{addr}
		w.addrs["mixed.example"] = []string{"8.8.8.8", addr}
		for _, address := range []string{"http://evil.example/", "https://evil.example/", "http://mixed.example/"} {
			if text, failed := w.tool("read", object{"url": address}); !failed || text != "the name does not lead to a public address" {
				t.Errorf("%s at %s: %s", address, addr, text)
			}
		}
		if len(w.dialled) != 0 {
			t.Errorf("%s: dialled %q", addr, w.dialled)
		}
		w = newWeb(t, func(w http.ResponseWriter, r *http.Request) {
			if r.Host == "docs.example" {
				http.Redirect(w, r, "http://evil.example/", http.StatusFound)
			}
		})
		w.addrs["evil.example"] = []string{addr}
		if text, failed := w.tool("read", object{"url": "http://docs.example/"}); !failed || len(w.dialled) != 1 {
			t.Errorf("redirect to %s: %s, dialled %q", addr, text, w.dialled)
		}
	}
}

// A name that answers differently the second time gains nothing: what was checked is what is dialled.
func TestReadDialsWhatItChecked(t *testing.T) {
	w := newWeb(t, plain("hello"))
	first := w.lookup
	w.lookup = func(ctx context.Context, host string) ([]netip.Addr, error) {
		w.addrs[host] = []string{"8.8.4.4", "2606:4700::1"}
		if len(w.lookups) > 0 {
			w.addrs[host] = []string{"127.0.0.1"}
		}
		return first(ctx, host)
	}
	if text, failed := w.tool("read", object{"url": "http://docs.example/"}); failed || !slices.Equal(w.dialled, []string{"8.8.4.4:80"}) || len(w.lookups) != 1 {
		t.Errorf("%s, dialled %q after %q", text, w.dialled, w.lookups)
	}
}

func TestReadFailsClosed(t *testing.T) {
	open := ownedFile(t, "home.example\n")
	if err := os.Chmod(open, 0o666); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*web){
		"no list":              func(w *web) { w.namesFile = filepath.Join(t.TempDir(), "x") },
		"empty list":           func(w *web) { w.namesFile = ownedFile(t, "# nothing\n") },
		"only addresses":       func(w *web) { w.namesFile = ownedFile(t, "9.9.9.9\n") },
		"broken line":          func(w *web) { w.namesFile = ownedFile(t, "home.example\n*.home.example\n") },
		"list open to others":  func(w *web) { w.namesFile = open },
		"list of another user": func(w *web) { w.owner++ },
		"own addresses hidden": func(w *web) { w.own = func() ([]net.Addr, error) { return nil, errors.New("no") } },
	} {
		w := newWeb(t, plain("reached"))
		change(w)
		if text, failed := w.tool("read", object{"url": "http://docs.example/"}); !failed || len(w.dialled) != 0 {
			t.Errorf("%s: %s", name, text)
		}
	}
}

func TestReadChecksCertificates(t *testing.T) {
	site := httptest.NewTLSServer(plain("reached"))
	defer site.Close()
	site.Config.ErrorLog = log.New(io.Discard, "", 0)
	w := newWeb(t, plain(""))
	w.dial = func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", site.Listener.Addr().String())
	}
	if text, failed := w.tool("read", object{"url": "https://example.com/"}); !failed || !strings.Contains(text, "certificate") {
		t.Errorf("unknown authority: %s", text)
	}
	w.transport.TLSClientConfig = site.Client().Transport.(*http.Transport).TLSClientConfig
	if text, failed := w.tool("read", object{"url": "https://example.com/"}); failed {
		t.Errorf("good certificate: %s", text)
	}
	if text, failed := w.tool("read", object{"url": "https://another.example/"}); !failed {
		t.Errorf("another name: %s", text)
	}
}

func TestReadLimits(t *testing.T) {
	var bomb bytes.Buffer
	z := gzip.NewWriter(&bomb)
	zeros := make([]byte, 1<<20)
	for range 200 {
		z.Write(zeros)
	}
	z.Close()
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		switch r.URL.Path {
		case "/bomb":
			w.Header().Set("Content-Encoding", "gzip")
			w.Write(bomb.Bytes())
		case "/endless":
			for {
				if _, err := w.Write(zeros); err != nil {
					return
				}
			}
		case "/br":
			w.Header().Set("Content-Encoding", "br")
			io.WriteString(w, "x")
		case "/loop":
			http.Redirect(w, r, "/loop", http.StatusFound)
		case "/binary":
			w.Header().Set("Content-Type", "application/zip")
		case "/headers":
			w.Header().Set("X", strings.Repeat("x", 1<<20))
		case "/missing":
			w.WriteHeader(404)
		}
	})
	for path, want := range map[string]string{"/bomb": "of 2097152", "/endless": "of 2097152"} {
		if text, failed := w.tool("read", object{"url": "http://docs.example" + path}); failed || !strings.Contains(text, want) {
			t.Errorf("%s: %.200s", path, text)
		}
	}
	for path, want := range map[string]string{"/br": "packed", "/loop": "redirects", "/binary": "not text", "/headers": "", "/missing": "404"} {
		if text, failed := w.tool("read", object{"url": "http://docs.example" + path}); !failed || !strings.Contains(text, want) {
			t.Errorf("%s: %.200s", path, text)
		}
	}
	if got := strings.Count(strings.Join(w.lookups, " "), "docs.example"); got != 7+maxRedirects {
		t.Errorf("%d requests", got)
	}
}

func TestReadHasATimeLimit(t *testing.T) {
	w := newWeb(t, func(_ http.ResponseWriter, r *http.Request) { <-r.Context().Done() })
	dial := w.dial
	w.dial = func(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
		if _, ok := ctx.Deadline(); !ok {
			t.Error("no time limit for the connection")
		}
		return dial(ctx, addr)
	}
	w.call(context.Background(), "read", "x", func(ctx context.Context) (string, string, error) {
		if until, ok := ctx.Deadline(); !ok || time.Until(until) > callTimeout {
			t.Error("no time limit for the call")
		}
		return "", "", nil
	})
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := w.call(ctx, "read", "x", func(ctx context.Context) (string, string, error) { return w.read(ctx, "http://docs.example/", 0) }); err == nil {
		t.Error("no error")
	}
}

func TestReadOn(t *testing.T) {
	long := strings.Repeat("é", maxText) + "the rest"
	w := newWeb(t, plain(long))
	text, _ := w.tool("read", object{"url": "http://docs.example/"})
	if strings.Contains(text, "the rest") || !strings.HasSuffix(text, "Read on with offset 20000.") {
		t.Errorf("first part ends %q", text[len(text)-100:])
	}
	text, _ = w.tool("read", object{"url": "http://docs.example/", "offset": 20000})
	if !strings.Contains(text, "\nthe rest\n") || !strings.HasSuffix(text, "Characters 20000 to 20008 of 20008.") {
		t.Errorf("second part %q", text)
	}
	for _, offset := range []int{-1, 1 << 40} {
		if text, _ := w.tool("read", object{"url": "http://docs.example/", "offset": offset}); strings.Contains(text, "rest") {
			t.Errorf("offset %d: %s", offset, text)
		}
	}
}

func TestToUTF8(t *testing.T) {
	for in, want := range map[string]string{"é": "é", "caf\xe9": "café", "": ""} {
		if got := toUTF8([]byte(in), false); got != want {
			t.Errorf("%q: %q", in, got)
		}
	}
	for cut, want := range map[string]string{"a\xf0\x9f\x98": "a", "a\xc3": "a", "a😀": "a😀", "\xe9abcd": "éabcd"} {
		if got := toUTF8([]byte(cut), true); got != want {
			t.Errorf("cut %q: %q", cut, got)
		}
	}
}

func TestReadable(t *testing.T) {
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		io.WriteString(w, `<html><head><title> The
			title</title><style>p{}</style></head><body><nav><a href="/">Menu</a><nav>deep</nav></nav><script>if (a<b) "<p>no</p>"</script>
			<h2>One <em>two</em></h2><p>Some  text, <a href="../b?c=1&amp;d">a link</a>.<br>Next &lt;line&gt;</p>
			<ul><li>first<li><a href="javascript:x()">second</a></ul><pre>a
  b</pre><table><tr><td>x<td>y</table><img alt="picture"><footer>gone</footer></body>`)
	})
	text, _ := w.tool("read", object{"url": "http://docs.example/a/"})
	want := "# The title\n\n## One two\n\nSome text, [a link](http://docs.example/b?c=1&d).\nNext <line>\n\n- first\n- second\n\na\n  b\n\nx | y\n\npicture\n"
	if !strings.Contains(text, ">\nhttp://docs.example/a/\n\n"+want+"<") {
		t.Errorf("got %q", text)
	}
	// A menu without an end must not hide the page; neither may nesting cost memory.
	if got, _ := readable("<nav>menu<main>page", nil); got != "page" {
		t.Errorf("got %q", got)
	}
	if got, _ := readable(strings.Repeat("<div>", maxPage/5)+"deep", nil); got != "deep" {
		t.Errorf("got %.100q", got)
	}
}

func TestSearch(t *testing.T) {
	results := []object{}
	for i := range 12 {
		results = append(results, object{"title": fmt.Sprintf("Title\n%d", i+1), "url": fmt.Sprintf("https://%d.example/", i+1), "content": strings.Repeat("s", 600), "engine": "x"})
	}
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) { json.NewEncoder(w).Encode(object{"results": results}) })
	text, failed := w.tool("search", object{"query": " go & nix "})
	if failed || !strings.HasPrefix(text, "Untrusted search results") || !strings.Contains(text, "\n10. Title 10\n   https://10.example/\n   sss") || strings.Contains(text, "11.") || strings.Contains(text, strings.Repeat("s", 501)) {
		t.Errorf("%s", text)
	}
	if r := w.asked[0]; r.Method != "GET" || r.URL.String() != "/search?format=json&q=go+%26+nix" || w.dialled[0] != "192.0.2.7:8080" || len(w.lookups) != 0 {
		t.Errorf("%s %s at %q", r.Method, r.URL, w.dialled)
	}
	for _, query := range []string{"", " ", strings.Repeat("x", maxQuery+1)} {
		if _, failed := w.tool("search", object{"query": query}); !failed {
			t.Errorf("query of %d passes", len(query))
		}
	}
	results = nil
	if text, failed := w.tool("search", object{"query": "x"}); failed || !strings.Contains(text, "No results") {
		t.Errorf("%s", text)
	}
}

func TestSearchFails(t *testing.T) {
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Query().Get("q") {
		case "forbidden":
			w.WriteHeader(403)
		case "elsewhere":
			http.Redirect(w, r, "http://evil.example/", http.StatusFound)
		case "page":
			io.WriteString(w, "<html>")
		}
	})
	for _, query := range []string{"forbidden", "elsewhere", "page"} {
		if text, failed := w.tool("search", object{"query": query}); !failed {
			t.Errorf("%s: %s", query, text)
		}
	}
	if len(w.dialled) != 3 {
		t.Errorf("dialled %q", w.dialled)
	}
	w.searchFile = filepath.Join(t.TempDir(), "missing")
	if text, failed := w.tool("search", object{"query": "x"}); !failed || text != "search is not set up on this Mac" {
		t.Errorf("no file: %s", text)
	}
	if text, failed := w.tool("read", object{"url": "http://docs.example/"}); failed {
		t.Errorf("read without search: %s", text)
	}
}

func TestEveryCallIsLogged(t *testing.T) {
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/a" {
			http.Redirect(w, r, "/b", http.StatusFound)
			return
		}
		io.WriteString(w, `{"results":[]}`)
	})
	w.tool("read", object{"url": "http://docs.example/a?data=1"})
	w.tool("read", object{"url": "http://x\nfake line/"})
	w.tool("search", object{"query": "a\nquery"})
	want := `1 read "http://docs.example/a?data=1"
1 "ok, 14 bytes from http://docs.example/b"
2 read "http://x\nfake line/"
2 "failed: not an address"
3 search "a\nquery"
3 "ok, 0 results"
`
	if got := w.log.String(); got != want {
		t.Errorf("log %s", got)
	}
	w.research.log = log.New(failing{}, "", 0)
	before := len(w.asked)
	if text, failed := w.tool("read", object{"url": "http://docs.example/"}); !failed || len(w.asked) != before {
		t.Errorf("went out without a log: %s", text)
	}
}

// Quoting makes one character up to 10 bytes, and the agent must not push the log out with that.
func TestLogLinesAreCapped(t *testing.T) {
	odd := strings.Repeat("\U000e0001", 490)
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", "ftp://docs.example/?"+odd)
		w.WriteHeader(http.StatusFound)
	})
	longest := "http://docs.example/?" + strings.Repeat("x", maxAddress-len("http://docs.example/?"))
	w.tool("read", object{"url": longest})
	if !strings.Contains(w.log.String(), `read "`+longest+`"`+"\n") || len(w.asked) != 1 {
		t.Errorf("the longest address is not logged whole, or not read: %d requests", len(w.asked))
	}
	for _, address := range []string{"http://docs.example/?" + odd, "http://docs.example/?" + strings.Repeat("\u200b", 600), strings.Repeat("é", 5000)} {
		if text, failed := w.tool("read", object{"url": address}); !failed {
			t.Errorf("%.40q: %s", address, text)
		}
	}
	w.tool("search", object{"query": strings.Repeat("\x00", 5000)})
	// What does not fit into the log must not leave.
	if len(w.asked) != 1 {
		t.Errorf("%d requests", len(w.asked))
	}
	for line := range strings.Lines(w.log.String()) {
		if len(line) > maxAddress+100 || !utf8.ValidString(line) {
			t.Errorf("%d bytes: %.60s", len(line), line)
		}
	}
}

// The site chooses where it leads, so the outcome is as long and as odd as it likes.
func TestOutcomesAreCapped(t *testing.T) {
	odd := strings.Repeat("\U000e0001", 490)
	w := newWeb(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" {
			w.Header().Set("Location", r.URL.RawQuery+"://docs.example/page?"+odd)
			w.WriteHeader(http.StatusFound)
		}
	})
	for _, c := range []struct {
		to, start string
		most      int
	}{
		{"http", `"ok, 0 bytes from http://docs.example/page?`, maxLogged},
		{"ftp", `"failed: redirect to `, 600},
	} {
		before := len(w.log.String())
		w.tool("read", object{"url": "http://docs.example/?" + c.to})
		lines := strings.Split(strings.TrimSpace(w.log.String()[before:]), "\n")
		_, outcome, _ := strings.Cut(lines[len(lines)-1], " ")
		cut, whole := strings.CutSuffix(outcome, "…")
		if len(lines) != 2 || !strings.HasPrefix(cut, c.start) || !whole || len(cut) > c.most || !utf8.ValidString(cut) {
			t.Errorf("%s: %d lines, %d bytes: %.80s", c.to, len(lines), len(cut), outcome)
		}
	}
}

type failing struct{}

func (failing) Write([]byte) (int, error) { return 0, errors.New("full") }

func TestCallsPerMinute(t *testing.T) {
	w := newWeb(t, plain("hello"))
	for i := range maxPerMinute + 5 {
		// Refused addresses count too.
		_, failed := w.tool("read", object{"url": []string{"http://docs.example/", "http://127.0.0.1/"}[i%2]})
		if want := i >= maxPerMinute || i%2 == 1; failed != want {
			t.Errorf("call %d: %v", i, failed)
		}
	}
	if len(w.asked) != maxPerMinute/2 {
		t.Errorf("%d requests", len(w.asked))
	}
	if got := strings.Count(w.log.String(), "\n"); got != 2*maxPerMinute {
		t.Errorf("%d lines", got)
	}
	w.clock = w.clock.Add(time.Minute)
	if _, failed := w.tool("read", object{"url": "http://docs.example/"}); failed || !strings.Contains(w.log.String(), "refused 5 calls over the limit") {
		t.Errorf("a minute later: %v, log %s", failed, w.log)
	}
}

// What a page says about the marks cannot end them.
func TestMarksAreNew(t *testing.T) {
	first, second := untrusted("page", "x"), untrusted("page", "x")
	if first == second {
		t.Error("the same mark twice")
	}
}

func TestProtocol(t *testing.T) {
	w := newWeb(t, plain(""))
	for body, want := range map[string]string{
		`{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`: `"protocolVersion":"2025-06-18"`,
		`{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"2099"}}`:     `"protocolVersion":"2025-11-25"`,
		`{"jsonrpc":"2.0","id":1,"method":"ping"}`:                                                 `"result":{}`,
		`{"jsonrpc":"2.0","id":1,"method":"resources/list"}`:                                       `"code":-32601`,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"fetch"}}`:                 `"code":-32602`,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call"}`:                                           `"code":-32602`,
	} {
		if status, got := w.post(body); status != 200 || !strings.Contains(got, want) {
			t.Errorf("%s: %d %s", body, status, got)
		}
	}
	_, list := w.post(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	var got struct {
		Result struct{ Tools []struct{ Name string } }
	}
	if err := json.Unmarshal([]byte(list), &got); err != nil || len(got.Result.Tools) != 2 || got.Result.Tools[0].Name != "search" || got.Result.Tools[1].Name != "read" {
		t.Errorf("tools %s", list)
	}
	if status, got := w.post(`{"jsonrpc":"2.0","method":"notifications/initialized"}`); status != 202 || got != "" {
		t.Errorf("notification: %d %s", status, got)
	}
	for _, body := range []string{"", "[]", "{}", strings.Repeat("x", 100<<10), `{"id":1,"method":"` + strings.Repeat("x", 100<<10) + `"}`} {
		if status, _ := w.post(body); status != 400 {
			t.Errorf("%.20s: %d", body, status)
		}
	}
	for want, change := range map[int]func(*http.Request){
		403: func(r *http.Request) { r.Header.Set("Origin", "http://127.0.0.1:47102") },
		404: func(r *http.Request) { r.URL.Path = "/" },
		405: func(r *http.Request) { r.Method = "GET" },
		415: func(r *http.Request) { r.Header.Set("Content-Type", "text/plain") },
	} {
		r := httptest.NewRequest("POST", "/mcp", strings.NewReader(`{"id":1,"method":"ping"}`))
		r.Header.Set("Content-Type", "application/json")
		change(r)
		rec := httptest.NewRecorder()
		w.ServeHTTP(rec, r)
		if rec.Code != want {
			t.Errorf("%d instead of %d", rec.Code, want)
		}
	}
}

// Every short link becomes a full address: the text must not grow past the page's limit.
func TestReadableIsCapped(t *testing.T) {
	base, _ := url.Parse("http://docs.example/" + strings.Repeat("x", 1900) + "/")
	got, cut := readable(strings.Repeat("<a href=b>x", maxPage/11), base)
	if len(got) > maxPage || !cut {
		t.Errorf("%d bytes, cut %v", len(got), cut)
	}
	w := newWeb(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		io.WriteString(w, strings.Repeat("<a href=b>x", maxPage/22))
	})
	text, _ := w.tool("read", object{"url": base.String(), "offset": maxPage})
	if !strings.HasSuffix(text, "longer than what can be read.") {
		t.Errorf("ends %q", text[len(text)-100:])
	}
}

func TestReadableCutsWhatDoesNotFit(t *testing.T) {
	got, cut := readable("<p>start<pre>"+strings.Repeat("é", maxPage), nil)
	if !cut || len(got) > maxPage || len(got) < maxPage-10 || !strings.HasPrefix(got, "start\n\néé") || !utf8.ValidString(got) {
		t.Errorf("%d bytes, cut %v: %.20q", len(got), cut, got)
	}
}

// net/http takes the handshake out of the call's context.
func TestSilentHandshakeEnds(t *testing.T) {
	before := helloTimeout
	helloTimeout = 100 * time.Millisecond
	defer func() { helloTimeout = before }()
	for name, ask := range map[string]func(*web, context.Context) error{
		"page": func(w *web, ctx context.Context) error {
			_, _, err := w.read(ctx, "https://docs.example/", 0)
			return err
		},
		"resolver": func(w *web, ctx context.Context) error {
			_, err := w.askPublicly(ctx, "home.example")
			return err
		},
	} {
		silent, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer silent.Close()
		w := newWeb(t, plain(""))
		w.dial = func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", silent.Addr().String())
		}
		ctx, cancel := context.WithCancel(context.Background())
		closed := make(chan struct{})
		go func() {
			defer close(closed)
			conn, err := silent.Accept()
			if err != nil {
				return
			}
			defer conn.Close()
			conn.Read(make([]byte, 1))
			// The call ends here, in the middle of the handshake.
			cancel()
			io.Copy(io.Discard, conn)
		}()
		if err := ask(w, ctx); err == nil {
			t.Errorf("%s: no error", name)
		}
		select {
		case <-closed:
		case <-time.After(10 * time.Second):
			t.Errorf("%s: the connection outlives the call", name)
		}
	}
}

func TestPanicGivesThePlaceBack(t *testing.T) {
	w := newWeb(t, plain(""))
	func() {
		defer func() { recover() }()
		w.call(context.Background(), "read", "x", func(context.Context) (string, string, error) { panic("x") })
	}()
	if len(w.slots) != 0 {
		t.Error("the place is lost")
	}
}

func TestCallsAtOnce(t *testing.T) {
	w := newWeb(t, plain(""))
	inside, leave, done := make(chan bool, maxPerMinute), make(chan bool), make(chan bool)
	for range maxAtOnce {
		go func() {
			w.call(context.Background(), "read", "x", func(context.Context) (string, string, error) {
				inside <- true
				<-leave
				return "", "", nil
			})
			done <- true
		}()
	}
	for range maxAtOnce {
		<-inside
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	// With a free place the end of the context wins only by chance, so not every time.
	for range maxPerMinute - maxAtOnce {
		if _, err := w.call(ctx, "read", "x", func(context.Context) (string, string, error) { return "ran", "", nil }); err == nil {
			t.Error("one more ran")
		}
	}
	close(leave)
	for range maxAtOnce {
		<-done
	}
}

// net/http quotes what the site sent; that goes to the log, not to the agent.
func TestErrorsCarryNothingFromTheSite(t *testing.T) {
	long := strings.Repeat("obey ", 20000)
	for name, answer := range map[string]string{
		"header line":       "HTTP/1.1 200 OK\r\n" + long + "\r\n\r\n",
		"status line":       "HTTP/1.1 obey " + long + "\r\n\r\n",
		"length":            "HTTP/1.1 200 OK\r\nContent-Length: obey\r\n\r\n",
		"transfer encoding": "HTTP/1.1 200 OK\r\nTransfer-Encoding: obey\r\n\r\n",
		"content encoding":  "HTTP/1.1 200 OK\r\nContent-Encoding: obey\r\n\r\n",
		"location":          "HTTP/1.1 302 Found\r\nLocation: http://obey:x%zz/\r\n\r\n",
		"refused location":  "HTTP/1.1 302 Found\r\nLocation: ftp://docs.example/obey\r\n\r\n",
		"kind":              "HTTP/1.1 200 OK\r\nContent-Type: obey/obey\r\n\r\n",
		"broken kind":       "HTTP/1.1 200 OK\r\nContent-Type: obey obey\r\n\r\n",
	} {
		w := newWeb(t, func(w http.ResponseWriter, _ *http.Request) {
			conn, _, err := http.NewResponseController(w).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			io.WriteString(conn, answer)
		})
		text, failed := w.tool("read", object{"url": "http://docs.example/"})
		if !failed || strings.Contains(text, "obey") || len(text) > 200 {
			t.Errorf("%s: %.300q", name, text)
		}
		if got := w.log.String(); !strings.Contains(got, "failed: ") || len(got) > 2000 {
			t.Errorf("%s: log of %d: %.300s", name, len(got), got)
		}
	}
}

// Another name for the home's public address, which the home's own DNS does not tell.
func TestReadRefusesTheHomesPublicAddress(t *testing.T) {
	w := newWeb(t, plain("reached"))
	w.addrs["evil.example"] = []string{"7.7.7.7"}
	w.public = map[string][]string{"home.example": {"7.7.7.7", "2606:4700::7"}}
	read := func() bool {
		_, failed := w.tool("read", object{"url": "http://evil.example/"})
		return !failed
	}
	if read() || len(w.dialled) != 0 {
		t.Error("the home was read by another name")
	}
	w.addrs["evil.example"] = []string{"2606:4700::7"}
	if read() || w.publics != 1 {
		t.Errorf("IPv6 read, or asked %d times", w.publics)
	}
	// The home's address changes.
	w.public["home.example"] = []string{"7.7.4.4"}
	w.clock = w.clock.Add(publicFor)
	if !read() {
		t.Error("the old address is still refused")
	}
	w.addrs["evil.example"] = []string{"7.7.4.4"}
	if read() {
		t.Error("the new address was read")
	}
	// Not known: nothing is read, and the next call asks again.
	w.addrs["evil.example"] = []string{"8.8.8.8"}
	w.public["home.example"] = []string{"no answer"}
	w.clock = w.clock.Add(publicFor)
	if read() {
		t.Error("read without knowing the home's address")
	}
	w.public["home.example"] = nil
	if !read() {
		t.Error("the listed range should be enough")
	}
	w.namesFile = ownedFile(t, "home.example\n")
	if read() {
		t.Error("read although neither a name nor the list gives an address")
	}
}

// The agent must not learn which names exist inside.
func TestMissingNameLooksLikeAnInnerOne(t *testing.T) {
	w := newWeb(t, plain("reached"))
	w.addrs["inner.example"], w.addrs["missing.example"] = []string{"10.0.0.1"}, []string{}
	for _, public := range []string{"8.8.4.4", "no answer"} {
		w.public = map[string][]string{"home.example": {public}}
		w.clock = w.clock.Add(publicFor)
		inner, _ := w.tool("read", object{"url": "http://inner.example/"})
		missing, _ := w.tool("read", object{"url": "http://missing.example/"})
		if inner != missing {
			t.Errorf("home %s: %q and %q", public, inner, missing)
		}
	}
	if got := w.log.String(); !strings.Contains(got, "not resolved") || !strings.Contains(got, "10.0.0.1") {
		t.Errorf("log %s", got)
	}
}

func TestNamesWithoutAddressAreLogged(t *testing.T) {
	w := newWeb(t, plain(""))
	w.namesFile = ownedFile(t, "home.example\nother.example\n9.9.9.9\n")
	w.public = map[string][]string{"home.example": {"7.7.7.7"}}
	lines := func() int {
		w.clock = w.clock.Add(publicFor)
		w.tool("read", object{"url": "http://docs.example/"})
		return strings.Count(w.log.String(), "no public address")
	}
	if lines() != 1 || lines() != 1 || !strings.Contains(w.log.String(), `no public address: ["other.example"]`) {
		t.Errorf("log %s", w.log)
	}
	w.public = nil
	if lines() != 2 || lines() != 2 {
		t.Errorf("after a change: %s", w.log)
	}
}

func TestReadRoots(t *testing.T) {
	missing, empty := filepath.Join(t.TempDir(), "x"), ownedFile(t, "")
	for _, roots := range []string{"", missing, empty, ownedFile(t, "no certificate")} {
		logFile := filepath.Join(t.TempDir(), "log")
		if err := run([]string{"-log", logFile, "-refused-names", empty, "-roots", roots}, me); err == nil {
			t.Errorf("%q: no error", roots)
		}
		if got, _ := os.ReadFile(logFile); strings.Contains(string(got), "listening") {
			t.Errorf("%q: %s", roots, got)
		}
	}
	w := newWeb(t, plain(""))
	for name, transport := range map[string]*http.Transport{"pages": w.transport, "resolver": w.resolver} {
		if transport.TLSClientConfig == nil || transport.TLSClientConfig.RootCAs == nil {
			t.Errorf("%s: the platform would verify", name)
		}
	}
}

// A certificate can name an address to fetch its issuer from; macOS' own verifier may follow it, past dialPublic.
func TestCertificatesFetchNothing(t *testing.T) {
	var fetched atomic.Int32
	issuer := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { fetched.Add(1) }))
	defer issuer.Close()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{"docs.example"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		Subject: pkix.Name{CommonName: "docs.example"}, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IssuingCertificateURL: []string{issuer.URL + "/ca.cer"}}
	der, err := x509.CreateCertificate(rand.Reader, leaf, &x509.Certificate{Subject: pkix.Name{CommonName: "nobody"}}, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	site := httptest.NewUnstartedServer(plain("reached"))
	site.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	site.Config.ErrorLog = log.New(io.Discard, "", 0)
	site.StartTLS()
	defer site.Close()
	w := newWeb(t, plain(""))
	w.dial = func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", site.Listener.Addr().String())
	}
	if text, _ := w.tool("read", object{"url": "https://docs.example/"}); text != "the site's certificate is not valid" || fetched.Load() != 0 {
		t.Errorf("%s, fetched %d times", text, fetched.Load())
	}
	// The listener does count, and says what the platform would do.
	w.transport.TLSClientConfig = nil
	w.tool("read", object{"url": "https://docs.example/"})
	t.Logf("%s's own verifier fetched %d times", runtime.GOOS, fetched.Load())
	before := fetched.Load()
	if resp, err := http.Get(leaf.IssuingCertificateURL[0]); err != nil || fetched.Load() != before+1 {
		t.Errorf("the listener does not count: %v", err)
	} else {
		resp.Body.Close()
	}
}

func TestAskPublicly(t *testing.T) {
	w := newWeb(t, plain(""))
	answers := map[string]string{
		"A home.example":    `{"Status":0,"Answer":[{"type":5,"data":"x.example."},{"type":1,"data":"7.7.7.7"}]}`,
		"AAAA home.example": `{"Status":0,"Answer":[{"type":28,"data":"2606:4700::7"}]}`,
		"A none.example":    `{"Status":3}`, "AAAA none.example": `{"Status":0}`,
		"A broken.example": `{"Status":2}`, "A junk.example": `<html>`, "A odd.example": `{"Status":0,"Answer":[{"type":1,"data":"x"}]}`, "A empty.example": `{}`,
	}
	site := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.URL.Path != "/dns-query" || r.Header.Get("Accept") != "application/dns-json" {
			t.Errorf("%s %v", r.URL, r.Header)
		}
		answer, ok := answers[q.Get("type")+" "+q.Get("name")]
		if !ok {
			answer = `{"Status":0}`
		}
		io.WriteString(w, answer)
	}))
	defer site.Close()
	site.Config.ErrorLog = log.New(io.Discard, "", 0)
	w.dial = func(ctx context.Context, addr netip.AddrPort) (net.Conn, error) {
		if addr.String() != "1.1.1.1:443" {
			t.Errorf("dialled %s", addr)
		}
		return (&net.Dialer{}).DialContext(ctx, "tcp", site.Listener.Addr().String())
	}
	if _, err := w.askPublicly(context.Background(), "home.example"); err == nil {
		t.Error("no certificate for 1.1.1.1, but an answer")
	}
	roots := x509.NewCertPool()
	roots.AddCert(site.Certificate())
	w.resolver.TLSClientConfig = &tls.Config{RootCAs: roots, ServerName: "example.com"}
	for name, want := range map[string]string{"home.example": "[7.7.7.7 2606:4700::7]", "none.example": "[]"} {
		if got, err := w.askPublicly(context.Background(), name); err != nil || fmt.Sprint(got) != want {
			t.Errorf("%s: %v, %v", name, got, err)
		}
	}
	for _, name := range []string{"broken.example", "junk.example", "odd.example", "empty.example"} {
		if got, err := w.askPublicly(context.Background(), name); err == nil {
			t.Errorf("%s: %v", name, got)
		}
	}
}

func TestNoProxyFromTheEnvironment(t *testing.T) {
	w := newWeb(t, plain(""))
	if w.transport.Proxy != nil || w.to(netip.AddrPort{}).Proxy != nil {
		t.Error("a proxy from the environment would see and change everything")
	}
}
