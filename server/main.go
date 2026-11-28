package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func env(name, fallback string) string {
	if value, ok := os.LookupEnv(name); ok {
		return value
	}
	return fallback
}
func tokenFromEnv(name string) (string, error) {
	value := os.Getenv(name)
	if path := os.Getenv(name + "_FILE"); path != "" {
		if value != "" {
			return "", fmt.Errorf("set only one of %s and %s_FILE", name, name)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("cannot read %s_FILE", name)
		}
		value = strings.TrimSpace(string(b))
	}
	if value != "" && (len(value) < 24 || strings.ContainsAny(value, " \r\n\t")) {
		return "", fmt.Errorf("%s requires a token of at least 24 non-whitespace characters", name)
	}
	return value, nil
}
func main() {
	if err := run(os.Args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return
		}
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
func run(args []string) error {
	if len(args) == 0 {
		args = []string{"serve"}
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	appToken := func() (string, error) {
		token, err := tokenFromEnv("WALKTHROUGH_TOKEN")
		if err == nil && token == "" {
			return "", errors.New("set WALKTHROUGH_TOKEN or WALKTHROUGH_TOKEN_FILE")
		}
		return token, err
	}
	switch args[0] {
	case "serve":
		f := flag.NewFlagSet("serve", flag.ContinueOnError)
		listen := f.String("listen", env("WALKTHROUGH_LISTEN", "127.0.0.1:8787"), "address to bind")
		data := f.String("data", env("WALKTHROUGH_DATA", "./data"), "private scan library directory")
		web := f.String("web", env("WALKTHROUGH_WEB", "./viewer/dist"), "built viewer directory, or empty for API-only")
		pub := f.String("origin", env("WALKTHROUGH_ORIGIN", ""), "public origin for a reverse proxy or named host")
		max := f.Int64("max-file-bytes", defaultMaxFile, "maximum size per uploaded file")
		if err := f.Parse(args[1:]); err != nil {
			return err
		}
		if f.NArg() != 0 || *max <= 0 {
			return errors.New("unexpected arguments or invalid upload limit")
		}
		token, err := appToken()
		if err != nil {
			return err
		}
		readerToken, err := tokenFromEnv("WALKTHROUGH_READ_TOKEN")
		if err != nil {
			return err
		}
		if readerToken == token {
			return errors.New("the library and read-only tokens must differ")
		}
		origin, err := parseOrigin(*pub)
		if err != nil {
			return err
		}
		assets, err := staticFS(*web)
		if err != nil {
			return err
		}
		lib, err := openStore(*data)
		if err != nil {
			return err
		}
		defer lib.close()
		if assets != nil {
			assetsRoot, err := filepath.EvalSymlinks(*web)
			if err != nil {
				return err
			}
			storeRoot, err := filepath.EvalSymlinks(lib.dir)
			if err != nil {
				return err
			}
			assetsRoot, err = filepath.Abs(assetsRoot)
			if err != nil {
				return err
			}
			rel, err := filepath.Rel(assetsRoot, storeRoot)
			if err == nil && (rel == "." || filepath.IsLocal(rel)) {
				return errors.New("the data directory must be outside the viewer directory")
			}
		}
		srv := &http.Server{Addr: *listen, Handler: libraryHandler(lib, token, readerToken, assets, origin, *max), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 32 << 10}
		listener, err := net.Listen("tcp", *listen)
		if err != nil {
			return err
		}
		log.Printf("OpenWalkthrough listening on %s", listener.Addr())
		done := make(chan error, 1)
		go func() { done <- srv.Serve(listener) }()
		select {
		case err = <-done:
			return err
		case <-ctx.Done():
			timeout, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			return srv.Shutdown(timeout)
		}
	case "mcp":
		f := flag.NewFlagSet("mcp", flag.ContinueOnError)
		endpoint := f.String("server", env("WALKTHROUGH_SERVER", "http://127.0.0.1:8787"), "library origin")
		if err := f.Parse(args[1:]); err != nil {
			return err
		}
		if f.NArg() != 0 {
			return errors.New("unexpected MCP arguments")
		}
		token, err := appToken()
		if err != nil {
			return err
		}
		reader, err := remoteLibrary(*endpoint, token)
		if err != nil {
			return err
		}
		return inspectionMCP(reader).Run(ctx, &mcp.StdioTransport{})
	default:
		return errors.New("usage: openwalkthrough serve [-h] | mcp [-h]")
	}
}
