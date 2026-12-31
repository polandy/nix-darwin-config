package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Added to opencode's own policy, so both apply: nothing in an answer or a mockup loads from, or sends to, another site.
const samePageOnly = "default-src 'self' 'unsafe-inline' 'unsafe-eval' data: blob:; base-uri 'self'; form-action 'self'; frame-ancestors 'self'"

// Headers that reach other sites whatever the policy says.
var elsewhere = []string{"Content-Security-Policy-Report-Only", "Reporting-Endpoints", "Report-To", "NEL", "Link", "Refresh", "Speculation-Rules", "Alt-Svc", "Clear-Site-Data"}

// finalOnly drops interim answers such as 103: they pass ModifyResponse by. ReverseProxy also clears all headers after one, so the forward's own cookies are set again.
type finalOnly struct {
	http.ResponseWriter
	cookies []string
}

func (w finalOnly) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (w finalOnly) WriteHeader(status int) {
	if status >= 200 || status == http.StatusSwitchingProtocols {
		if len(w.cookies) > 0 {
			w.Header()["Set-Cookie"] = w.cookies
		}
		w.ResponseWriter.WriteHeader(status)
	}
}

// noTrailers drops them once the body is read: ReverseProxy copies them after ModifyResponse.
type noTrailers struct {
	io.ReadCloser
	from *http.Response
}

func (b noTrailers) Close() error {
	err := b.ReadCloser.Close()
	b.from.Trailer = nil
	return err
}

// The pf job renews its marker every 5 minutes.
const readyFor = 10 * time.Minute

// filtered says why the port must not be open: pf's allowlist not loaded lately, or empty.
func filtered(marker string) error {
	info, err := os.Stat(marker)
	if err != nil {
		return err
	}
	if age := time.Since(info.ModTime()); age > readyFor {
		return fmt.Errorf("%s is %s old", marker, age.Round(time.Second))
	}
	content, err := os.ReadFile(marker)
	if err != nil {
		return err
	}
	if clients, err := strconv.Atoi(strings.TrimSpace(string(content))); err != nil || clients < 1 {
		return fmt.Errorf("%s names no clients", marker)
	}
	return nil
}

// newWayIn passes what has the password to target, the agent's server: that one can be the agent itself, so password and browser are protected here.
func newWayIn(target netip.AddrPort, k keys, logger *log.Logger, now func() time.Time) http.Handler {
	failed := newRefusals(logger, now)
	upstream := &httputil.ReverseProxy{
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(&url.URL{Scheme: "http", Host: target.String()})
			// opencode compares it with Origin.
			r.Out.Host = r.In.Host
			r.Out.SetBasicAuth(user, k.server)
			// The session, and those of the parent domain, such as a single sign-on's.
			r.Out.Header.Del("Cookie")
		},
		ModifyResponse: func(r *http.Response) error {
			for _, name := range elsewhere {
				r.Header.Del(name)
			}
			r.Header.Del("Set-Cookie")
			own := slices.DeleteFunc(r.Header.Values("Content-Security-Policy"), func(policy string) bool {
				return strings.Contains(strings.ToLower(policy), "report-")
			})
			r.Header["Content-Security-Policy"] = append(own, samePageOnly)
			// After a 101 the body is the connection.
			if r.StatusCode != http.StatusSwitchingProtocols {
				r.Trailer = nil
				r.Body = noTrailers{r.Body, r}
			}
			return nil
		},
		Transport: &http.Transport{
			DisableCompression: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialAddr(ctx, target)
			},
		},
		FlushInterval: -1,
		ErrorLog:      log.New(io.Discard, "", 0),
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			if r.Context().Err() == nil {
				logger.Printf("opencode: %v", err)
			}
			http.Error(w, "agent-proxy: no answer from opencode", http.StatusBadGateway)
		},
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := unwanted(r); err != nil {
			logger.Printf("refused: %v", err)
			http.Error(w, "agent-proxy: "+err.Error(), http.StatusForbidden)
			return
		}
		if !k.admit(w, r, failed) {
			return
		}
		if err := http.NewResponseController(w).EnableFullDuplex(); err != nil {
			logger.Printf("full duplex: %v", err)
		}
		upstream.ServeHTTP(finalOnly{w, w.Header().Values("Set-Cookie")}, r)
	})
}

func unwanted(r *http.Request) error {
	// Sandboxed frames send "null", but so can any other site; opencode runs commands on a POST, and a WebSocket is a terminal.
	if r.Header.Get("Origin") == "null" && (r.Method != http.MethodGet && r.Method != http.MethodHead || r.Header.Get("Upgrade") != "") {
		return errors.New("request from an unknown site")
	}
	// opencode trusts a few foreign origins whatever its config says. Apps send none, or not http.
	if origin, err := url.Parse(r.Header.Get("Origin")); err != nil || strings.HasPrefix(origin.Scheme, "http") && !strings.EqualFold(origin.Host, r.Host) {
		return errors.New("request from another site")
	}
	// It would answer later pages in the browser, without the policy.
	if r.Header.Get("Service-Worker") != "" {
		return errors.New("service worker")
	}
	// The password in an address ends up in logs and histories.
	if r.URL.Query().Has("auth_token") {
		return errors.New("password in the address")
	}
	return nil
}
