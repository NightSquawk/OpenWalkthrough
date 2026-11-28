package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"testing/fstest"
	"time"
)

func TestPrivateDesktop(t *testing.T) {
	host := "127.0.0.1:43210"
	h := desktopHandler(host, fstest.MapFS{"index.html": &fstest.MapFile{Data: []byte("local viewer")}}, &windows{})
	for _, tc := range []struct {
		path, host, origin string
		want               int
	}{{"/", host, "", 200}, {"/desktop/session", host, "", 200}, {"/desktop/session", "arbitrary.test", "", 421}, {"/desktop/session", host, "https://another.example", 403}, {"/api/v1/scans", host, "", 503}} {
		req := httptest.NewRequest("GET", "http://"+tc.host+tc.path, nil)
		req.Header.Set("Origin", tc.origin)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != tc.want {
			t.Fatalf("%s %s: got %d, want %d", tc.host, tc.path, w.Code, tc.want)
		}
		if tc.path == "/desktop/session" && tc.want == 200 {
			var data struct{ Desktop bool }
			if json.NewDecoder(w.Body).Decode(&data) != nil || !data.Desktop {
				t.Fatal("missing desktop handshake")
			}
		}
	}
}
func TestTabClosureStopsViewer(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	tabs := &windows{grace: 15 * time.Millisecond, stop: cancel}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { tabs.track(r, w) }))
	defer server.Close()
	response, err := http.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-ctx.Done():
		t.Fatal("stopped with a tab open")
	default:
	}
	response.Body.Close()
	select {
	case <-ctx.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("viewer still running")
	}
}
