// agent-proxy: the ways out for the agent account and the way in to its server, see docs/user/ammi.md.
package main

import (
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"time"
)

const maxLogBytes = 5 << 20

func main() {
	if err := run(os.Args[1:], 0); err != nil {
		os.Exit(1)
	}
}

// run serves until it fails. owner is the uid that must own the target file.
func run(args []string, owner uint32) error {
	flags := flag.NewFlagSet("agent-proxy", flag.ContinueOnError)
	port := flags.Uint("port", 0, "port on 127.0.0.1")
	logFile := flags.String("log", "", "log file")
	target := flags.String("target", "", "forward HTTP to the address in this file; the arguments are the allowed paths. Without it: CONNECT proxy, the arguments are the allowed host:port")
	server := flags.String("server", "", "pass everything to this <ip>:<port>, listening on every IPv4 address; needs the next four")
	ready := flags.String("ready", "", "marker of the pf job that limits the port")
	outsideFile := flags.String("password", "", "file with the password that -server's clients need")
	insideFile := flags.String("server-password", "", "file with the password of -server itself")
	agentGroup := flags.Uint("agent-group", 0, "gid that must not own the file of -password")
	names := flags.String("refused-names", "", "read the web for the agent, but no name in this file; needs the next two")
	search := flags.String("search", "", "file with the address of the search server")
	rootsFile := flags.String("roots", "", "PEM file with the certificate authorities")
	if err := flags.Parse(args); err != nil {
		return err
	}
	size := int64(maxLogBytes)
	if *names != "" {
		size = maxResearchLog
	}
	out, err := openLog(*logFile, size)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent-proxy:", err)
		return err
	}
	defer out.Close()
	logger := log.New(out, "", log.LstdFlags)

	err = serve(options{*port, *target, owner, *server, *ready, *outsideFile, *insideFile, uint32(*agentGroup), *names, *search, *rootsFile, flags.Args()}, logger)
	logger.Print("not running: ", err)
	return err
}

type options struct {
	port        uint
	target      string
	owner       uint32
	server      string
	ready       string
	outsideFile string
	insideFile  string
	agentGroup  uint32
	names       string
	search      string
	rootsFile   string
	allowed     []string
}

func serve(o options, logger *log.Logger) error {
	var handler http.Handler
	var err error
	network, host := "tcp", "127.0.0.1"
	// Must hold before the port opens and as long as it is open.
	var condition func() error
	switch {
	case o.server != "":
		var addr netip.AddrPort
		var k keys
		if addr, err = netip.ParseAddrPort(o.server); err != nil {
			break
		}
		if k, err = readKeys(o.outsideFile, o.insideFile, o.owner, o.agentGroup); err == nil {
			handler = newWayIn(addr, k, logger, time.Now)
		}
		network, host = "tcp4", "0.0.0.0"
		condition = func() error {
			if now, err := readKeys(o.outsideFile, o.insideFile, o.owner, o.agentGroup); err != nil || now != k {
				return errors.Join(errors.New("a password changed"), err)
			}
			return filtered(o.ready)
		}
	case o.target != "":
		var addr netip.AddrPort
		if addr, err = readTarget(o.target, o.owner); err == nil {
			handler, err = newForward(addr, o.allowed, logger)
		}
		condition = func() error { return sameTarget(o.target, o.owner, addr) }
	case o.names != "":
		var roots *x509.CertPool
		if roots, err = readRoots(o.rootsFile); err == nil {
			handler = newResearch(o.names, o.search, o.owner, roots, logger)
		}
	default:
		handler, err = newProxy(o.allowed, logger)
	}
	if err == nil && condition != nil {
		err = condition()
	}
	if err != nil {
		return err
	}
	listener, err := net.Listen(network, fmt.Sprintf("%s:%d", host, o.port))
	if err != nil {
		return err
	}
	logger.Print("listening on ", listener.Addr())
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 64 << 10, ErrorLog: logger}
	defer server.Close()
	ended := make(chan error, 2)
	go func() { ended <- server.Serve(listener) }()
	if condition != nil {
		go func() { ended <- watch(condition) }()
	}
	return <-ended
}

// watch returns once the condition no longer holds.
func watch(condition func() error) error {
	for range time.Tick(recheck) {
		if err := condition(); err != nil {
			return err
		}
	}
	return nil
}
