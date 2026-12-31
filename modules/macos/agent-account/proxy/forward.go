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
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

var recheck = 30 * time.Second

// sameTarget fails once the file no longer gives the address in use.
func sameTarget(file string, owner uint32, inUse netip.AddrPort) error {
	if now, err := readTarget(file, owner); err != nil || now != inUse {
		return fmt.Errorf("address in use no longer valid: %s changed (%v)", file, err)
	}
	return nil
}

func newForward(target netip.AddrPort, paths []string, logger *log.Logger) (http.Handler, error) {
	if len(paths) == 0 {
		return nil, errors.New("no allowed path")
	}
	return forward(target, paths, logger), nil
}

func forward(target netip.AddrPort, paths []string, logger *log.Logger) http.Handler {
	upstream := &httputil.ReverseProxy{
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(&url.URL{Scheme: "http", Host: target.String()})
			r.Out.Header.Del("Upgrade")
			r.Out.Header.Del("Connection")
		},
		// ReverseProxy would turn a 101 into a tunnel, where the path list no longer applies.
		ModifyResponse: func(r *http.Response) error {
			if r.StatusCode == http.StatusSwitchingProtocols {
				return errors.New("refused to switch protocols")
			}
			return nil
		},
		// No proxy from the environment, and only ever this address.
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
				logger.Printf("model server: %v", err)
			}
			http.Error(w, "agent-proxy: no answer from the model server", http.StatusBadGateway)
		},
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// RawPath is set when the path is encoded in an unusual way.
		if r.URL.RawPath != "" || !slices.Contains(paths, r.URL.Path) {
			logger.Printf("refused path %.100q", r.URL.Path)
			http.Error(w, "agent-proxy: path not on the list", http.StatusForbidden)
			return
		}
		// Otherwise the server may close the request body when the answer starts, and the transport then cuts the answer off.
		if err := http.NewResponseController(w).EnableFullDuplex(); err != nil {
			logger.Printf("full duplex: %v", err)
		}
		upstream.ServeHTTP(w, r)
	})
}

// readTarget reads one <ip>:<port> from a file that only its owner can change.
func readTarget(file string, owner uint32) (none netip.AddrPort, err error) {
	content, err := readOwned(file, owner)
	if err != nil {
		return none, err
	}
	target, err := netip.ParseAddrPort(strings.TrimSpace(content))
	if err != nil || target.Port() == 0 {
		return none, fmt.Errorf("%s must hold exactly one <ip>:<port>", file)
	}
	target = netip.AddrPortFrom(target.Addr().Unmap(), target.Port())
	own, err := net.InterfaceAddrs()
	if err != nil {
		return none, err
	}
	// Loopback or an address of this Mac would open its own services.
	if !target.Addr().IsGlobalUnicast() || target.Addr().Zone() != "" || isOwn(target.Addr(), own) {
		return none, fmt.Errorf("%s must hold the address of another machine", file)
	}
	return target, nil
}

// readOwned reads a file that only its owner can change.
func readOwned(file string, owner uint32) (string, error) {
	for _, path := range []string{filepath.Dir(file), file} {
		if err := ownedBy(path, owner, 0o022); err != nil {
			return "", err
		}
	}
	content, err := os.ReadFile(file)
	return string(content), err
}

func ownedBy(path string, owner uint32, closed os.FileMode) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || stat.Uid != owner || info.Mode().Perm()&closed != 0 {
		return fmt.Errorf("%s must be owned by uid %d, without the mode bits %03o", path, owner, closed)
	}
	return nil
}

func isOwn(addr netip.Addr, own []net.Addr) bool {
	return slices.ContainsFunc(own, func(a net.Addr) bool {
		n, ok := a.(*net.IPNet)
		return ok && n.IP.Equal(addr.AsSlice())
	})
}
