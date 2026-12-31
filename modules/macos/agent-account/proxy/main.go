// agent-proxy: the two ways out for the agent account, see docs/user/ammi.md.
package main

import (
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
	if err := flags.Parse(args); err != nil {
		return err
	}
	out, err := openLog(*logFile, maxLogBytes)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent-proxy:", err)
		return err
	}
	defer out.Close()
	logger := log.New(out, "", log.LstdFlags)

	err = serve(*port, *target, owner, flags.Args(), logger)
	logger.Print("not running: ", err)
	return err
}

func serve(port uint, target string, owner uint32, allowed []string, logger *log.Logger) error {
	var handler http.Handler
	var addr netip.AddrPort
	var err error
	if target != "" {
		if addr, err = readTarget(target, owner); err == nil {
			handler, err = newForward(addr, allowed, logger)
		}
	} else {
		handler, err = newProxy(allowed, logger)
	}
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return err
	}
	logger.Print("listening on ", listener.Addr())
	server := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 64 << 10, ErrorLog: logger}
	defer server.Close()
	ended := make(chan error, 2)
	go func() { ended <- server.Serve(listener) }()
	if target != "" {
		go func() { ended <- watchTarget(target, owner, addr) }()
	}
	return <-ended
}
