package main

import (
	"compress/gzip"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

const (
	maxAddress   = 2000
	maxQuery     = 400
	maxPage      = 2 << 20
	maxText      = 20000 // characters in one answer
	maxRedirects = 5
	maxResults   = 10
	maxPerMinute = 20
	maxAtOnce    = 3
	callTimeout  = 25 * time.Second
	// How long a new public address of the home can go unnoticed.
	publicFor = 5 * time.Minute
	// The address and the query of every call count, and the agent decides how many there are: at the limit both files last for about 20 hours.
	maxResearchLog = 50 << 20
	maxLogged      = maxAddress + 50 // bytes of one quoted text: room for the longest address and what the outcome says about it
)

// research reads the web for the agent. The agent chooses an address or a query, nothing else.
type research struct {
	namesFile  string
	searchFile string
	owner      uint32
	lookup     func(context.Context, string) ([]netip.Addr, error)
	dial       func(context.Context, netip.AddrPort) (net.Conn, error)
	own        func() ([]net.Addr, error)
	now        func() time.Time
	transport  *http.Transport
	resolver   *http.Transport
	publicly   func(context.Context, string) ([]netip.Addr, error)
	log        *log.Logger
	limit      limit
	slots      chan struct{}
	calls      atomic.Int64
	home       home
}

// home keeps the public addresses of the listed names for a while.
type home struct {
	sync.Mutex
	list   refusedNames
	addrs  []netip.Addr
	silent []string // names without an address
	until  time.Time
}

// said is an error for the agent. All others can quote the site, so they go only to the log.
type said string

func (s said) Error() string { return string(s) }

// readRoots gives a pool of its own: with the system's, macOS verifies, and may fetch what a certificate names.
func readRoots(file string) (*x509.CertPool, error) {
	content, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(content) {
		return nil, fmt.Errorf("%s holds no certificate", file)
	}
	return roots, nil
}

func newResearch(namesFile, searchFile string, owner uint32, roots *x509.CertPool, logger *log.Logger) *research {
	r := &research{namesFile: namesFile, searchFile: searchFile, owner: owner, log: logger, dial: dialAddr, own: net.InterfaceAddrs, now: time.Now, limit: limit{most: maxPerMinute}, slots: make(chan struct{}, maxAtOnce)}
	r.publicly = r.askPublicly
	r.resolver = r.to(netip.MustParseAddrPort("1.1.1.1:443"))
	r.resolver.TLSClientConfig = &tls.Config{RootCAs: roots}
	r.lookup = func(ctx context.Context, host string) ([]netip.Addr, error) {
		return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	}
	// No proxy from the environment and no connection kept: every request dials, and every dial is checked.
	r.transport = &http.Transport{DialContext: r.dialPublic, TLSHandshakeTimeout: helloTimeout, TLSClientConfig: &tls.Config{RootCAs: roots}, DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 256 << 10}
	return r
}

// to connects to one address, whatever the request says.
func (r *research) to(target netip.AddrPort) *http.Transport {
	return &http.Transport{TLSHandshakeTimeout: helloTimeout, DisableKeepAlives: true, DisableCompression: true, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return r.dial(ctx, target)
	}}
}

// limit counts calls in windows of one minute.
type limit struct {
	most int
	sync.Mutex
	start  time.Time
	calls  int
	missed int
}

// take says whether a call may run, and how many were refused since the last one that did.
func (l *limit) take(now time.Time) (ok bool, missed int) {
	l.Lock()
	defer l.Unlock()
	if now.Sub(l.start) >= time.Minute {
		l.start, l.calls = now, 0
	}
	if l.calls >= l.most {
		l.missed++
		return false, 0
	}
	l.calls++
	missed, l.missed = l.missed, 0
	return true, missed
}

// call logs what will go out, runs the tool and logs the outcome; without the first line nothing goes out.
func (r *research) call(ctx context.Context, tool, subject string, run func(context.Context) (text, outcome string, err error)) (string, error) {
	ok, missed := r.limit.take(r.now())
	if !ok {
		return "", said(fmt.Sprintf("more than %d calls in a minute: wait a minute", maxPerMinute))
	}
	if missed > 0 {
		r.log.Printf("refused %d calls over the limit", missed)
	}
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()
	call := r.calls.Add(1)
	line, whole := quoted(subject, maxLogged)
	if err := r.log.Output(2, fmt.Sprintf("%d %s %s", call, tool, line)); err != nil {
		return "", said("the log cannot be written")
	}
	if !whole {
		return "", said("too long, or too many characters that are not printable")
	}
	text, outcome, err := "", "", error(said("too many calls at once"))
	select {
	case r.slots <- struct{}{}:
		func() {
			defer func() { <-r.slots }()
			text, outcome, err = run(ctx)
		}()
	case <-ctx.Done():
	}
	if err == nil {
		line, _ = quoted(outcome, maxLogged)
		r.log.Printf("%d %s", call, line)
		return text, nil
	}
	line, _ = quoted("failed: "+err.Error(), 600)
	r.log.Printf("%d %s", call, line)
	var certificate *tls.CertificateVerificationError
	var plain said
	switch {
	case errors.As(err, &plain):
		return "", plain
	case errors.As(err, &certificate):
		return "", said("the site's certificate is not valid")
	}
	return "", said("no usable answer from the site")
}

// quoted limits bytes, not characters: one that is not printable takes up to 10.
func quoted(s string, most int) (line string, whole bool) {
	if line = strconv.Quote(s); len(line) <= most {
		return line, true
	}
	return strings.ToValidUTF8(line[:most], "") + "…", false
}

type refusedNames struct {
	names    []string
	prefixes []netip.Prefix
}

var domain = regexp.MustCompile(`^([a-z0-9_-]+\.)+[a-z][a-z0-9-]*$`)

// readNames fails when the list is missing, broken or empty: then no page is read.
func readNames(file string, owner uint32) (list refusedNames, err error) {
	content, err := readOwned(file, owner)
	if err != nil {
		return list, err
	}
	for line := range strings.Lines(content) {
		line, _, _ = strings.Cut(line, "#")
		line = strings.ToLower(strings.TrimSpace(line))
		if line == "" {
			continue
		}
		if domain.MatchString(line) {
			list.names = append(list.names, line)
		} else if prefix, err := netip.ParsePrefix(line); err == nil {
			list.prefixes = append(list.prefixes, prefix.Masked())
		} else if addr, err := netip.ParseAddr(line); err == nil {
			list.prefixes = append(list.prefixes, netip.PrefixFrom(addr, addr.BitLen()))
		} else {
			return refusedNames{}, fmt.Errorf("%s: %q is neither a name nor an address", file, line)
		}
	}
	if len(list.names) == 0 {
		return refusedNames{}, fmt.Errorf("%s holds no name", file)
	}
	return list, nil
}

func (r *research) refused() (refusedNames, error) {
	list, err := readNames(r.namesFile, r.owner)
	if err != nil {
		r.log.Print("no pages: ", err)
		return list, said("reading pages is not set up on this Mac")
	}
	return list, nil
}

// check is for the first address and every redirect. Only names in plain ASCII: net/http would turn other letters into them later.
func (r *research) check(u *url.URL) error {
	list, err := r.refused()
	if err != nil {
		return err
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	switch port := u.Port(); {
	case len(u.String()) > maxAddress:
		return said(fmt.Sprintf("address longer than %d characters", maxAddress))
	case u.Scheme != "http" && u.Scheme != "https":
		return said("only http and https")
	case u.User != nil:
		return said("no user name or password in the address")
	case !domain.MatchString(host):
		return said("the address needs a full host name, in ASCII (xn--), not a number")
	case port != "" && port != map[string]string{"http": "80", "https": "443"}[u.Scheme]:
		return said("only the standard ports")
	case slices.ContainsFunc(list.names, func(name string) bool { return host == name || strings.HasSuffix(host, "."+name) }):
		return said("this name is refused")
	}
	u.Host = host
	return nil
}

// atHome gives the public addresses of the listed names. The usual resolver would answer with the inner ones.
func (r *research) atHome(ctx context.Context, list refusedNames) ([]netip.Addr, error) {
	r.home.Lock()
	defer r.home.Unlock()
	if r.now().Before(r.home.until) && slices.Equal(list.names, r.home.list.names) && slices.Equal(list.prefixes, r.home.list.prefixes) {
		return r.home.addrs, nil
	}
	var all []netip.Addr
	var silent []string
	for _, name := range list.names {
		addrs, err := r.publicly(ctx, name)
		if err != nil {
			return nil, fmt.Errorf("%w: %s: %w", errHome, name, err)
		}
		if len(addrs) == 0 {
			silent = append(silent, name)
		}
		all = append(all, addrs...)
	}
	if !slices.Equal(silent, r.home.silent) {
		r.log.Printf("listed names with no public address: %q", silent)
		r.home.silent = silent
	}
	if len(all)+len(list.prefixes) == 0 {
		return nil, errHome
	}
	r.home.list, r.home.addrs, r.home.until = list, all, r.now().Add(publicFor)
	return all, nil
}

const (
	errHome      = said("the home's public address is not known, so no page is read")
	errNotPublic = said("the name does not lead to a public address")
)

// askPublicly asks a public resolver by its address and over HTTPS, so nothing at home can answer in its place.
func (r *research) askPublicly(ctx context.Context, name string) (addrs []netip.Addr, err error) {
	for kind, number := range map[string]int{"A": 1, "AAAA": 28} {
		resp, err := r.get(ctx, &http.Client{Transport: r.resolver}, "https://1.1.1.1/dns-query?"+url.Values{"name": {name}, "type": {kind}}.Encode(), "application/dns-json")
		if err != nil {
			return nil, err
		}
		content, _, err := body(resp)
		resp.Body.Close()
		if err != nil {
			return nil, err
		}
		var answer struct {
			Status *int
			Answer []struct {
				Type int
				Data string
			}
		}
		// 0: answered, 3: no such name.
		if err := json.Unmarshal(content, &answer); err != nil || answer.Status == nil || *answer.Status != 0 && *answer.Status != 3 {
			return nil, fmt.Errorf("resolver: %.100q", content)
		}
		for _, a := range answer.Answer {
			if a.Type != number {
				continue
			}
			addr, err := netip.ParseAddr(a.Data)
			if err != nil {
				return nil, err
			}
			addrs = append(addrs, addr)
		}
	}
	slices.SortFunc(addrs, netip.Addr.Compare)
	return addrs, nil
}

// Besides what allPublic refuses: documentation and relays.
var reserved = prefixes("192.0.2.0/24", "192.88.99.0/24", "198.51.100.0/24", "203.0.113.0/24", "2001:db8::/32", "3fff::/20")

// dialPublic looks the name up once and connects to exactly the addresses it checked.
func (r *research) dialPublic(ctx context.Context, _, address string) (net.Conn, error) {
	target, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	// The transport hands on no deadline.
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	list, err := r.refused()
	if err != nil {
		return nil, err
	}
	home, err := r.atHome(ctx, list)
	if err != nil {
		return nil, err
	}
	own, err := r.own()
	if err != nil {
		return nil, err
	}
	// Last, so that no other error tells an inner name from a missing one.
	addrs, err := r.lookup(ctx, target)
	if err != nil || len(addrs) == 0 {
		return nil, fmt.Errorf("%w: not resolved: %v", errNotPublic, err)
	}
	refused := func(a netip.Addr) bool {
		a = a.Unmap()
		return nearOwn(a, own) || slices.Contains(home, a) || slices.ContainsFunc(slices.Concat(reserved, list.prefixes), func(p netip.Prefix) bool { return p.Contains(a) })
	}
	if !allPublic(addrs) || slices.ContainsFunc(addrs, refused) {
		return nil, fmt.Errorf("%w: %v", errNotPublic, addrs)
	}
	if conn := connect(ctx, r.dial, addrs, port); conn != nil {
		return conn, nil
	}
	return nil, said("no connection")
}

// nearOwn covers the networks of this Mac. IPv6 needs no NAT, so the home's other networks have public addresses too: a site gets a /48 at most.
func nearOwn(addr netip.Addr, own []net.Addr) bool {
	return slices.ContainsFunc(own, func(a net.Addr) bool {
		n, ok := a.(*net.IPNet)
		if !ok {
			return false
		}
		mine, _ := netip.AddrFromSlice(n.IP)
		if mine = mine.Unmap(); mine.Is4() {
			return n.Contains(addr.AsSlice())
		}
		site, err := mine.WithZone("").Prefix(48)
		return err == nil && site.Contains(addr)
	})
}

func (r *research) get(ctx context.Context, client *http.Client, address, accept string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, said("not an address")
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (compatible; agent-proxy)")
	req.Header.Set("Accept-Encoding", "gzip")
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	resp, err := client.Do(req)
	var wrapped *url.Error
	if errors.As(err, &wrapped) {
		// Without the address, which the log line has already.
		err = wrapped.Err
	}
	return resp, err
}

// body reads at most maxPage bytes, counted after unpacking.
func body(resp *http.Response) (content []byte, cut bool, err error) {
	var from io.Reader = resp.Body
	switch strings.ToLower(resp.Header.Get("Content-Encoding")) {
	case "":
	case "gzip":
		if from, err = gzip.NewReader(resp.Body); err != nil {
			return nil, false, err
		}
	default:
		return nil, false, said("the answer is packed in a way that is not supported")
	}
	content, err = io.ReadAll(io.LimitReader(from, maxPage+1))
	if len(content) > maxPage {
		return content[:maxPage], true, nil
	}
	return content, false, err
}

func (r *research) read(ctx context.Context, address string, offset int) (text, outcome string, err error) {
	u, err := url.Parse(address)
	if err != nil {
		return "", "", said("not an address")
	}
	if offset < 0 {
		return "", "", said("offset below 0")
	}
	if err := r.check(u); err != nil {
		return "", "", err
	}
	client := &http.Client{Transport: r.transport, CheckRedirect: func(next *http.Request, via []*http.Request) error {
		if len(via) > maxRedirects {
			return said(fmt.Sprintf("more than %d redirects", maxRedirects))
		}
		next.Header.Del("Referer")
		if err := r.check(next.URL); err != nil {
			return fmt.Errorf("redirect to %.200q: %w", next.URL, err)
		}
		return nil
	}}
	resp, err := r.get(ctx, client, u.String(), "")
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", "", said(fmt.Sprintf("the site answers %d", resp.StatusCode))
	}
	content, cut, err := body(resp)
	if err != nil {
		return "", "", err
	}
	contentType := resp.Header.Get("Content-Type")
	if contentType == "" {
		contentType = http.DetectContentType(content)
	}
	kind, _, err := mime.ParseMediaType(contentType)
	if err != nil {
		return "", "", fmt.Errorf("content type %.100q", contentType)
	}
	page := toUTF8(content, cut)
	switch {
	case kind == "text/html" || kind == "application/xhtml+xml":
		var full bool
		page, full = readable(page, resp.Request.URL)
		cut = cut || full
	case !strings.HasPrefix(kind, "text/") && kind != "application/json" && !strings.HasSuffix(kind, "+json"):
		return "", "", said("the answer is not text")
	}
	all := []rune(page)
	from := min(offset, len(all))
	to := min(from+maxText, len(all))
	note := fmt.Sprintf("Characters %d to %d of %d.", from, to, len(all))
	if to < len(all) {
		note += fmt.Sprintf(" Read on with offset %d.", to)
	} else if cut {
		note += " The page is longer than what can be read."
	}
	final := resp.Request.URL.String()
	return untrusted("page", final+"\n\n"+string(all[from:to])) + "\n" + note, fmt.Sprintf("ok, %d bytes from %s", len(content), final), nil
}

// toUTF8 takes what is not UTF-8 for Latin-1. A cut can split the last character.
func toUTF8(content []byte, cut bool) string {
	for i := 1; cut && i < utf8.UTFMax && !utf8.Valid(content); i++ {
		if whole := content[:max(0, len(content)-i)]; utf8.Valid(whole) {
			content = whole
		}
	}
	if utf8.Valid(content) {
		return string(content)
	}
	out := make([]rune, len(content))
	for i, b := range content {
		out[i] = rune(b)
	}
	return string(out)
}

func (r *research) search(ctx context.Context, query string) (text, outcome string, err error) {
	if query = strings.TrimSpace(query); query == "" || len(query) > maxQuery {
		return "", "", said(fmt.Sprintf("the query needs 1 to %d characters", maxQuery))
	}
	target, err := readTarget(r.searchFile, r.owner)
	if err != nil {
		r.log.Print("no search: ", err)
		return "", "", said("search is not set up on this Mac")
	}
	client := &http.Client{
		Transport:     r.to(target),
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := r.get(ctx, client, "http://"+target.String()+"/search?"+url.Values{"q": {query}, "format": {"json"}}.Encode(), "")
	if err != nil {
		r.log.Print("search server: ", err)
		return "", "", said("no answer from the search server")
	}
	defer resp.Body.Close()
	content, _, err := body(resp)
	var answer struct {
		Results []struct{ Title, URL, Content string }
	}
	if resp.StatusCode != http.StatusOK || err != nil || json.Unmarshal(content, &answer) != nil {
		return "", "", said(fmt.Sprintf("the search server answers %d, or not in JSON", resp.StatusCode))
	}
	results := answer.Results[:min(maxResults, len(answer.Results))]
	var out strings.Builder
	for i, result := range results {
		fmt.Fprintf(&out, "%d. %s\n   %s\n   %s\n", i+1, oneLine(result.Title, 200), oneLine(result.URL, maxAddress), oneLine(result.Content, 500))
	}
	if len(results) == 0 {
		out.WriteString("No results.\n")
	}
	return untrusted("search results", out.String()), fmt.Sprintf("ok, %d results", len(results)), nil
}

func oneLine(s string, most int) string {
	s = strings.Join(strings.Fields(s), " ")
	if all := []rune(s); len(all) > most {
		return string(all[:most]) + "…"
	}
	return s
}
