// Command vxmeta is a virtax host service that serves cloud-init's NoCloud data source to
// the machines of its worker, each with its own identity.
//
// The worker starts it with --listen=ADDRESS (the service's address, usually
// 169.254.169.254), --config=FILE (the operator's config as JSON) and --worker=SOCKET
// (where the worker answers Hosted.WhoIs). See README.md.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/Pradumnasaraf/vxmeta/guest"
	"github.com/Pradumnasaraf/vxmeta/internal/meta"
)

// port is cloud-init's: a NoCloud seedfrom address names no port.
const port = 80

func main() {
	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	if err := run(log); err != nil {
		log.Error("vxmeta stopped", "error", err)
		os.Exit(1)
	}
}

func run(log *slog.Logger) error {
	listen := flag.String("listen", "", "the address to serve on, given by the worker")
	configPath := flag.String("config", "", "the operator's config as JSON, given by the worker")
	workerSocket := flag.String("worker", "", "the worker's socket for Hosted calls, given by the worker")
	flag.Parse()
	if *listen == "" || *configPath == "" || *workerSocket == "" {
		return errors.New("--listen=, --config= and --worker= are all needed; the worker gives them")
	}
	addr, err := netip.ParseAddr(*listen)
	if err != nil {
		return fmt.Errorf("--listen=%s: %w", *listen, err)
	}

	config, err := meta.LoadConfig(*configPath)
	if err != nil {
		return err
	}
	worker, err := meta.DialWorker(*workerSocket)
	if err != nil {
		return err
	}
	defer worker.Close()

	server := &http.Server{
		Addr:              netip.AddrPortFrom(addr, port).String(),
		Handler:           meta.NewServer(config, worker, guest.CloudConfig(), log).Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
	}
	listener, err := net.Listen("tcp", server.Addr)
	if err != nil {
		return err
	}
	log.Info("vxmeta listens", "address", server.Addr, "profiles", len(config.Profiles))

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	served := make(chan error, 1)
	go func() { served <- server.Serve(listener) }()
	select {
	case err := <-served:
		return err
	case <-ctx.Done():
	}
	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return server.Shutdown(shutdown)
}
