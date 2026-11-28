package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

var testToken = strings.Repeat("w", 32)
var readerToken = strings.Repeat("r", 32)

func testServer(t *testing.T) (*store, *httptest.Server) {
	t.Helper()
	lib, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = lib.close() })
	origin, _ := parseOrigin("https://unit.example")
	s := httptest.NewServer(libraryHandler(lib, testToken, readerToken, fstest.MapFS{"index.html": &fstest.MapFile{Data: []byte("synthetic viewer")}}, origin, 2048))
	t.Cleanup(s.Close)
	return lib, s
}
func request(t *testing.T, url, method, token string, body []byte, headers map[string]string) (int, http.Header, []byte) {
	t.Helper()
	r, err := http.NewRequest(method, url, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range headers {
		if k == "Host" {
			r.Host = v
		} else {
			r.Header.Set(k, v)
		}
	}
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, resp.Header, b
}
func TestSharedLibrary(t *testing.T) {
	lib, s := testServer(t)
	api := s.URL + "/api/v1/scans"
	create := []byte(`{"id":"36109d01-e083-452e-90d1-ebef0cc6c9cd","title":"Synthetic room"}`)
	check := func(code int, method, url, token string, b []byte, h map[string]string) []byte {
		t.Helper()
		c, _, out := request(t, url, method, token, b, h)
		if c != code {
			t.Fatalf("%s %s: got %d, want %d: %s", method, url, c, code, out)
		}
		return out
	}
	check(200, "GET", s.URL, "", nil, nil)
	check(401, "GET", api, "", nil, nil)
	check(403, "GET", api, testToken, nil, map[string]string{"Origin": "https://elsewhere.example"})
	check(403, "GET", api, testToken, nil, map[string]string{"Host": "elsewhere.example"})
	check(200, "GET", api, testToken, nil, map[string]string{"Host": "unit.example", "Origin": "https://unit.example"})
	check(401, "POST", api, readerToken, create, nil)
	check(400, "POST", api, testToken, []byte(`{"title":"T"} null`), nil)
	check(201, "POST", api, testToken, create, nil)
	check(200, "POST", api, testToken, create, nil)
	check(409, "POST", api, testToken, bytes.Replace(create, []byte("Synthetic room"), []byte("Different"), 1), nil)
	id := "36109d01-e083-452e-90d1-ebef0cc6c9cd"
	fileURL := api + "/" + id + "/files/"
	asset := fileURL + "Room.glb"
	payload := []byte("glTFsynthetic-test")
	check(400, "PUT", fileURL+"a%2Fb", testToken, payload, nil)
	check(413, "PUT", asset, testToken, make([]byte, 2049), nil)
	check(404, "GET", asset, testToken, nil, nil)
	check(201, "PUT", asset, testToken, payload, nil)
	check(200, "PUT", asset, testToken, payload, nil)
	check(409, "PUT", asset, testToken, []byte("different"), nil)
	check(412, "PUT", asset, testToken, payload, map[string]string{"If-None-Match": "*"})
	check(412, "PUT", asset, testToken, payload, map[string]string{"If-Match": "stale"})
	check(401, "PUT", asset, readerToken, payload, nil)
	c, h, rangeBytes := request(t, asset, "GET", readerToken, nil, map[string]string{"Range": "bytes=0-3"})
	sum := sha256.Sum256(payload)
	if c != 206 || string(rangeBytes) != "glTF" || h.Get("ETag") != `"`+hex.EncodeToString(sum[:])+`"` {
		t.Fatal(c, h, string(rangeBytes))
	}
	check(200, "PUT", asset, testToken, []byte("new"), map[string]string{"If-Match": h.Get("ETag")})
	check(304, "GET", asset, readerToken, nil, map[string]string{"If-None-Match": `"` + fmt.Sprintf("%x", sha256.Sum256([]byte("new"))) + `"`})
	codes := make(chan int, 2)
	for _, data := range []string{"one", "two"} {
		go func(b string) {
			code, _, _ := request(t, fileURL+"Same.jpg", "PUT", testToken, []byte(b), nil)
			codes <- code
		}(data)
	}
	a, b := <-codes, <-codes
	if !(a == 201 && b == 409 || b == 201 && a == 409) {
		t.Fatal(a, b)
	}
	if _, err := openStore(lib.dir); err == nil {
		t.Fatal("duplicate writer permitted")
	}
	out := check(200, "GET", api, readerToken, nil, nil)
	var inventory scanList
	if json.Unmarshal(out, &inventory) != nil || len(inventory.Scans) != 1 || len(inventory.Scans[0].Files) != 2 {
		t.Fatal(string(out))
	}
}
func TestReopenStore(t *testing.T) {
	dir := t.TempDir()
	lib, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	v, _, err := lib.create(createInput{Title: "One"})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err = lib.put(v.ID, "1.jpg", strings.NewReader("original"), "", false); err != nil {
		t.Fatal(err)
	}
	err = lib.close()
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(dir, "staging", "interrupted"), []byte("discard"), 0600); err != nil {
		t.Fatal(err)
	}
	lib, err = openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer lib.close()
	v, err = lib.get(v.ID)
	if err != nil || len(v.Files) != 1 {
		t.Fatal(err)
	}
	staged, err := os.ReadDir(filepath.Join(dir, "staging"))
	if err != nil || len(staged) != 0 {
		t.Fatal(staged, err)
	}
}

type testBearer struct{}

func (testBearer) RoundTrip(req *http.Request) (*http.Response, error) {
	r := req.Clone(req.Context())
	r.Header.Set("Authorization", "Bearer "+readerToken)
	return http.DefaultTransport.RoundTrip(r)
}
func TestMCPProcess(t *testing.T) {
	if os.Getenv("OW_SUBPROCESS_TEST") != "1" {
		return
	}
	err := run([]string{"mcp"})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0)
}
func TestBothMCPTransports(t *testing.T) {
	lib, s := testServer(t)
	v, _, err := lib.create(createInput{Title: "Test"})
	if err != nil {
		t.Fatal(err)
	}
	file := "Plan + Δ (1).json"
	body := `{"test":true}`
	_, _, err = lib.put(v.ID, file, strings.NewReader(body), "", false)
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestMCPProcess$")
	cmd.Env = append(os.Environ(), "OW_SUBPROCESS_TEST=1", "WALKTHROUGH_TOKEN_FILE=", "WALKTHROUGH_TOKEN="+readerToken, "WALKTHROUGH_SERVER="+s.URL)
	cmd.Stderr = os.Stderr
	httpTransport := &mcp.StreamableClientTransport{Endpoint: s.URL + "/mcp", HTTPClient: &http.Client{Transport: testBearer{}}, DisableStandaloneSSE: true, MaxRetries: -1}
	for name, transport := range map[string]mcp.Transport{"http": httpTransport, "stdio": &mcp.CommandTransport{Command: cmd}} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			client := mcp.NewClient(&mcp.Implementation{Name: "synthetic", Version: "1"}, nil)
			sess, err := client.Connect(ctx, transport, nil)
			if err != nil {
				t.Fatal(err)
			}
			defer sess.Close()
			tools, err := sess.ListTools(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			names := []string{}
			for _, tool := range tools.Tools {
				names = append(names, tool.Name)
				if !tool.Annotations.ReadOnlyHint {
					t.Fatal(tool.Name)
				}
			}
			sort.Strings(names)
			if strings.Join(names, ",") != "get_scan,list_scans" {
				t.Fatal(names)
			}
			list, err := sess.CallTool(ctx, &mcp.CallToolParams{Name: "list_scans", Arguments: map[string]any{}})
			if err != nil || list.IsError {
				t.Fatal(list, err)
			}
			got, err := sess.CallTool(ctx, &mcp.CallToolParams{Name: "get_scan", Arguments: map[string]any{"id": v.ID}})
			if err != nil || got.IsError {
				t.Fatal(got, err)
			}
			link := "walkthrough://scans/" + v.ID + "/files/" + url.PathEscape(file)
			text := got.Content[0].(*mcp.TextContent).Text
			if !strings.Contains(text, link) {
				t.Fatal(text)
			}
			res, err := sess.ReadResource(ctx, &mcp.ReadResourceParams{URI: link})
			if err != nil {
				t.Fatal(err)
			}
			if len(res.Contents) != 1 || res.Contents[0].Text != body {
				t.Fatal(res)
			}
			_, err = sess.ReadResource(ctx, &mcp.ReadResourceParams{URI: "walkthrough://scans/" + v.ID + "/files/absent.json"})
			if err == nil {
				t.Fatal("missing file returned success")
			}
		})
	}
}

type brokenUpload struct{ sent bool }

func (b *brokenUpload) Read(p []byte) (int, error) {
	if !b.sent {
		b.sent = true
		return copy(p, "partial bytes"), nil
	}
	return 0, io.ErrUnexpectedEOF
}
func TestIncompleteReplacement(t *testing.T) {
	lib, _ := testServer(t)
	v, _, err := lib.create(createInput{Title: "Synthetic"})
	if err != nil {
		t.Fatal(err)
	}
	before, _, err := lib.put(v.ID, "old.jpg", strings.NewReader("complete"), "", false)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err = lib.put(v.ID, "old.jpg", &brokenUpload{}, etag(before), false); err == nil {
		t.Fatal("interrupted transfer reported success")
	}
	reader := localReader{lib}
	still, err := reader.readFile(context.Background(), v.ID, "old.jpg")
	if err != nil || string(still) != "complete" {
		t.Fatal(string(still), err)
	}
	entries, err := os.ReadDir(filepath.Join(lib.dir, "staging"))
	if err != nil || len(entries) != 0 {
		t.Fatal(entries, err)
	}
}
