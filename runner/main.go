package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

var version = "dev"

const (
	daemonName       = "rail-runner"
	remoteHelperName = "git-remote-rail"
	signName         = "rail-sign"
)

func main() {
	os.Exit(run(os.Args))
}

func run(args []string) int {
	switch filepath.Base(args[0]) {
	case remoteHelperName:
		return remoteHelperMain(args[1:])
	case signName:
		return signMain(args[1:])
	}

	if len(args) > 1 {
		switch args[1] {
		case "version", "--version", "-version":
			fmt.Println(version)
			return 0
		case sshProxyCmd:
			return sshProxyMain(args[2:])
		}
	}

	if shouldRunInit() {
		return initMain(args)
	}
	cfg, err := configFromEnv()
	if err != nil {
		fmt.Fprintln(os.Stderr, "rail-runner:", err)
		return 1
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if err := newDaemon(cfg).Run(ctx); err != nil && ctx.Err() == nil {
		fmt.Fprintln(os.Stderr, "rail-runner:", err)
		return 1
	}
	return 0
}
