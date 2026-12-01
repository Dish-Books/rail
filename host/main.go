// Command rail-host is the root daemon on the Mac that lends Rail's tasks its
// iOS Simulator and Android emulator. It keeps one WebSocket to Rail, the
// control socket of docs/sandbox-hosts.md, and over it makes a macOS user for
// each task and deletes it when the task ends, and carries each SSH
// connection a task's pod makes to the Mac to sshd on loopback, where a
// certificate Rail signs lets it in as the task's user. It also builds each
// project's cache. docs/mac-host.md covers setting a Mac up for it.
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"syscall"
)

// version is set at build time with -ldflags "-X main.version=...".
var version = "dev"

const defaultConfigPath = "/etc/rail-host/config.json"

func main() {
	os.Exit(run(context.Background(), os.Args[1:], os.Stdout, os.Stderr, realSystem{}))
}

// run is main without its exit, so tests can drive it. It returns once ctx
// ends or a signal asks it to stop.
func run(ctx context.Context, args []string, stdout, stderr io.Writer, sys System) int {
	flags := flag.NewFlagSet("rail-host", flag.ContinueOnError)
	flags.SetOutput(stderr)
	configPath := flags.String("config", defaultConfigPath, "the root-only config file")
	check := flags.Bool("check", false, "check the config and exit, printing no secrets")
	showVersion := flags.Bool("version", false, "print the version and exit")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if *showVersion {
		fmt.Fprintln(stdout, version)
		return 0
	}

	logger := log.New(stderr, "", log.LstdFlags)
	cfg, err := loadConfig(*configPath, os.Geteuid())
	if err != nil {
		logger.Print(err)
		return 1
	}
	if *check {
		fmt.Fprintln(stdout, cfg.summary())
		return 0
	}

	ctx, stop := signal.NotifyContext(ctx, syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	h := newHost(cfg, *configPath, sys, logger)
	if err := h.Run(ctx); err != nil {
		logger.Print(err)
		return 1
	}
	return 0
}
