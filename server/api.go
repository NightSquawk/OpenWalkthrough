package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

const defaultMaxFile = int64(4 << 30)

func jsonResponse(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}
func apiError(w http.ResponseWriter, err error) {
	status := http.StatusInternalServerError
	msg := "library storage unavailable"
	var oversized *http.MaxBytesError
	switch {
	case errors.Is(err, errInvalid):
		status = 400
		msg = err.Error()
	case errors.Is(err, fs.ErrNotExist):
		status = 404
		msg = "scan or file not found"
	case errors.Is(err, errConflict):
		status = 409
		msg = err.Error()
	case errors.Is(err, errStale):
		status = 412
		msg = err.Error()
	case errors.As(err, &oversized):
		status = 413
		msg = "file exceeds server limit"
	}
	jsonResponse(w, status, map[string]string{"error": msg})
}
func fileType(name string) string {
	switch strings.ToLower(path.Ext(name)) {
	case ".glb":
		return "model/gltf-binary"
	case ".gltf":
		return "model/gltf+json"
	case ".json":
		return "application/json"
	case ".pdf":
		return "application/pdf"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".png":
		return "image/png"
	default:
		return "application/octet-stream"
	}
}

func api(s *store, maxFile int64) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/v1/scans", func(w http.ResponseWriter, r *http.Request) {
		v, err := s.list()
		if err != nil {
			apiError(w, err)
			return
		}
		jsonResponse(w, 200, v)
	})
	mux.HandleFunc("POST /api/v1/scans", func(w http.ResponseWriter, r *http.Request) {
		var in createInput
		d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
		d.DisallowUnknownFields()
		if d.Decode(&in) != nil || d.Decode(new(any)) != io.EOF {
			jsonResponse(w, 400, map[string]string{"error": "expected a scan title and optional UUID"})
			return
		}
		v, newScan, err := s.create(in)
		if err != nil {
			apiError(w, err)
			return
		}
		status := 200
		if newScan {
			status = 201
		}
		w.Header().Set("Location", "/api/v1/scans/"+v.ID)
		jsonResponse(w, status, v)
	})
	mux.HandleFunc("GET /api/v1/scans/{id}", func(w http.ResponseWriter, r *http.Request) {
		v, err := s.get(strings.ToLower(r.PathValue("id")))
		if err != nil {
			apiError(w, err)
			return
		}
		jsonResponse(w, 200, v)
	})
	mux.HandleFunc("PUT /api/v1/scans/{id}/files/{name}", func(w http.ResponseWriter, r *http.Request) {
		if r.ContentLength > maxFile {
			apiError(w, &http.MaxBytesError{Limit: maxFile})
			return
		}
		v, added, err := s.put(strings.ToLower(r.PathValue("id")), r.PathValue("name"), http.MaxBytesReader(w, r.Body, maxFile), r.Header.Get("If-Match"), r.Header.Get("If-None-Match") == "*")
		if err != nil {
			apiError(w, err)
			return
		}
		w.Header().Set("ETag", etag(v))
		status := 200
		if added {
			status = 201
		}
		jsonResponse(w, status, v)
	})
	mux.HandleFunc("GET /api/v1/scans/{id}/files/{name}", func(w http.ResponseWriter, r *http.Request) {
		reader, f, err := s.openFile(strings.ToLower(r.PathValue("id")), r.PathValue("name"))
		if err != nil {
			apiError(w, err)
			return
		}
		defer reader.Close()
		w.Header().Set("ETag", etag(f))
		w.Header().Set("Content-Type", fileType(f.Name))
		w.Header().Set("Content-Security-Policy", "sandbox; default-src 'none'")
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": f.Name}))
		http.ServeContent(w, r, f.Name, time.Time{}, reader)
	})
	return mux
}
func loopback(host string) bool {
	return strings.EqualFold(host, "localhost") || net.ParseIP(host).IsLoopback()
}
func hostOnly(host string) string {
	if h, _, err := net.SplitHostPort(host); err == nil {
		return h
	}
	return strings.Trim(host, "[]")
}
func parseOrigin(text string) (*url.URL, error) {
	if text == "" {
		return nil, nil
	}
	u, err := url.Parse(text)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil || u.Path != "" && u.Path != "/" || u.RawQuery != "" || u.Fragment != "" {
		return nil, errors.New("public origin must be an absolute HTTP(S) origin")
	}
	u.Path = ""
	return u, nil
}
func libraryHandler(s *store, token, readerToken string, web fs.FS, origin *url.URL, maxFile int64) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/api/", api(s, maxFile))
	mcpServer := inspectionMCP(localReader{s})
	mux.Handle("/mcp", mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return mcpServer }, &mcp.StreamableHTTPOptions{Stateless: true, JSONResponse: true, DisableLocalhostProtection: origin != nil, MaxRequestBodyBytes: 1 << 20}))
	if web != nil {
		public := http.FileServerFS(web)
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet && r.Method != http.MethodHead {
				w.Header().Set("Allow", "GET, HEAD")
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			p := strings.TrimPrefix(r.URL.Path, "/")
			if p == "" {
				p = "index.html"
			}
			if !fs.ValidPath(p) {
				http.NotFound(w, r)
				return
			}
			st, err := fs.Stat(web, p)
			if err != nil || st.IsDir() {
				http.NotFound(w, r)
				return
			}
			public.ServeHTTP(w, r)
		})
	}
	want := sha256.Sum256([]byte(token))
	readWant := sha256.Sum256([]byte(readerToken))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Trusted reverse proxies preserve the configured Host. Forwarded headers are never trusted.
		host := hostOnly(r.Host)
		ip := net.ParseIP(host)
		if !loopback(host) && ip == nil && (origin == nil || !strings.EqualFold(r.Host, origin.Host)) {
			http.Error(w, "unconfigured Host; set WALKTHROUGH_ORIGIN", 403)
			return
		}
		if o := r.Header.Get("Origin"); o != "" {
			scheme := "http"
			if r.TLS != nil {
				scheme = "https"
			}
			if origin != nil && strings.EqualFold(r.Host, origin.Host) {
				scheme = origin.Scheme
			}
			if !strings.EqualFold(o, scheme+"://"+r.Host) {
				http.Error(w, "origin not allowed", 403)
				return
			}
		}
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if r.URL.Path == "/mcp" || strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
			raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
			given := sha256.Sum256([]byte(raw))
			readOnly := readerToken != "" && subtle.ConstantTimeCompare(readWant[:], given[:]) == 1
			readRoute := r.URL.Path == "/mcp" || r.Method == http.MethodGet || r.Method == http.MethodHead
			if !ok || (subtle.ConstantTimeCompare(want[:], given[:]) != 1 && !(readOnly && readRoute)) {
				w.Header().Set("WWW-Authenticate", `Bearer realm="OpenWalkthrough"`)
				http.Error(w, "bearer token required", 401)
				return
			}
		}
		mux.ServeHTTP(w, r)
	})
}
func staticFS(dir string) (fs.FS, error) {
	if dir == "" {
		return nil, nil
	}
	if _, err := os.Stat(path.Join(dir, "index.html")); err != nil {
		return nil, errors.New("viewer index.html missing; build the viewer or pass -web '' for API-only")
	}
	return os.DirFS(dir), nil
}
