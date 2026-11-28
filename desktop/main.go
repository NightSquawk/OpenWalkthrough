// OpenWalkthrough Desktop hosts the bundled viewer on a private loopback port.
package main

import (
	"context"
	"embed"
	"encoding/json"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"sync"
	"time"
)

//go:embed all:assets
var assets embed.FS

// Each open viewer tab holds an event stream. Keep the server alive across
// page reloads and back navigation, then let it exit after the last tab closes.
type windows struct {
	mu    sync.Mutex
	count int
	timer *time.Timer
	grace time.Duration
	stop  context.CancelFunc
}

func (w *windows) idleAfter(delay time.Duration) {
	if w.timer != nil {
		w.timer.Stop()
	}
	if delay <= 0 {
		return
	}
	w.timer = time.AfterFunc(delay, func() {
		w.mu.Lock()
		defer w.mu.Unlock()
		if w.count == 0 {
			w.stop()
		}
	})
}

func (w *windows) track(r *http.Request, out http.ResponseWriter) {
	w.mu.Lock()
	if w.timer != nil {
		w.timer.Stop()
	}
	w.count++
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.count--
		if w.count == 0 {
			w.idleAfter(w.grace)
		}
	}()
	out.Header().Set("Content-Type", "text/event-stream")
	out.Header().Set("Cache-Control", "no-store")
	fmt.Fprint(out, ": OpenWalkthrough desktop\n\n")
	if err := http.NewResponseController(out).Flush(); err != nil {
		return
	}
	<-r.Context().Done()
}

func desktopHandler(host string, content fs.FS, tabs *windows) http.Handler {
	router := http.NewServeMux()
	router.HandleFunc("GET /desktop/session", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		json.NewEncoder(w).Encode(map[string]bool{"desktop": true})
	})
	router.HandleFunc("GET /desktop/lifetime", func(w http.ResponseWriter, r *http.Request) { tabs.track(r, w) })
	router.HandleFunc("GET /api/", func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "Open your self-hosted library to use shared scans.", http.StatusServiceUnavailable)
	})
	router.Handle("GET /", http.FileServerFS(content))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host {
			http.Error(w, "Unrecognized host", http.StatusMisdirectedRequest)
			return
		}
		if origin := r.Header.Get("Origin"); origin != "" && origin != "http://"+host {
			http.Error(w, "Unrecognized origin", http.StatusForbidden)
			return
		}
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Frame-Options", "SAMEORIGIN")
		router.ServeHTTP(w, r)
	})
}

func openWindow(url string) error {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", url)
	case "windows":
		cmd = exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", url)
	default:
		cmd = exec.Command("xdg-open", url)
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}

func run() error {
	noOpen := flag.Bool("no-open", false, "Print the loopback URL and serve until interrupted")
	flag.Parse()
	content, err := fs.Sub(assets, "assets")
	if err != nil {
		return err
	}
	if _, err = fs.Stat(content, "index.html"); err != nil {
		return fmt.Errorf("viewer assets missing; run scripts/package.py to build the desktop app")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	host := listener.Addr().String()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	tabs := &windows{stop: stop}
	if !*noOpen {
		tabs.grace = 90 * time.Second
		tabs.idleAfter(5 * time.Minute)
	}
	server := &http.Server{Handler: desktopHandler(host, content, tabs), ReadHeaderTimeout: 10 * time.Second, BaseContext: func(net.Listener) context.Context { return ctx }}
	go func() { <-ctx.Done(); _ = server.Close() }()
	url := "http://" + host + "/"
	fmt.Println(url)
	if !*noOpen {
		if err = openWindow(url); err != nil {
			fmt.Fprintln(os.Stderr, "Open this URL in your browser:", url)
		}
	}
	if err = server.Serve(listener); err == http.ErrServerClosed {
		return nil
	}
	return err
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
