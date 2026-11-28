package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

const maxResourceBytes = 4 << 20

// Both transports expose exactly the same read operations. The desktop stdio
// process obtains data via the normal authenticated API, even on the same host.
type libraryReader interface {
	listScans(context.Context) (scanList, error)
	getScan(context.Context, string) (scan, error)
	readFile(context.Context, string, string) ([]byte, error)
}
type localReader struct{ s *store }

func (l localReader) listScans(context.Context) (scanList, error)        { return l.s.list() }
func (l localReader) getScan(_ context.Context, id string) (scan, error) { return l.s.get(id) }
func (l localReader) readFile(_ context.Context, id, name string) ([]byte, error) {
	f, _, err := l.s.openFile(id, name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return boundedRead(f, maxResourceBytes)
}
func boundedRead(r io.Reader, limit int64) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(b)) > limit {
		return nil, errors.New("resource exceeds the MCP response limit; use the viewer or file API")
	}
	return b, nil
}

type remoteReader struct {
	endpoint, token string
	c               *http.Client
}

func remoteLibrary(text, token string) (remoteReader, error) {
	origin, err := parseOrigin(text)
	if err != nil || origin == nil {
		return remoteReader{}, errors.New("server URL must be an absolute HTTP(S) origin")
	}
	if origin.Scheme != "https" && !loopback(origin.Hostname()) {
		return remoteReader{}, errors.New("use HTTPS for a remote library or a loopback tunnel")
	}
	return remoteReader{origin.String(), token, &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}, nil
}
func (l remoteReader) fetch(ctx context.Context, route string, limit int64) ([]byte, error) {
	r, err := http.NewRequestWithContext(ctx, "GET", l.endpoint+"/api/v1/scans"+route, nil)
	if err != nil {
		return nil, err
	}
	r.Header.Set("Authorization", "Bearer "+l.token)
	res, err := l.c.Do(r)
	if err != nil {
		return nil, errors.New("could not reach configured library")
	}
	defer res.Body.Close()
	if res.StatusCode == 404 {
		return nil, fs.ErrNotExist
	}
	if res.StatusCode != 200 {
		return nil, fmt.Errorf("library returned HTTP %d", res.StatusCode)
	}
	return boundedRead(res.Body, limit)
}
func (l remoteReader) listScans(ctx context.Context) (scanList, error) {
	var v scanList
	b, err := l.fetch(ctx, "", 32<<20)
	if err == nil {
		err = json.Unmarshal(b, &v)
	}
	return v, err
}
func (l remoteReader) getScan(ctx context.Context, id string) (scan, error) {
	if !uuidPattern.MatchString(id) {
		return scan{}, errInvalid
	}
	var v scan
	b, err := l.fetch(ctx, "/"+id, 16<<20)
	if err == nil {
		err = json.Unmarshal(b, &v)
	}
	return v, err
}
func (l remoteReader) readFile(ctx context.Context, id, name string) ([]byte, error) {
	if !uuidPattern.MatchString(id) || !validName(name) {
		return nil, errInvalid
	}
	return l.fetch(ctx, "/"+id+"/files/"+url.PathEscape(name), maxResourceBytes)
}

type scanHeader struct {
	ID    string `json:"id"`
	Title string `json:"title"`
	Files int    `json:"fileCount"`
}
type inventory struct {
	Scans []scanHeader `json:"scans"`
}
type fileLink struct {
	fileInfo
	URI string `json:"uri"`
}
type scanDetail struct {
	ID    string     `json:"id"`
	Title string     `json:"title"`
	Files []fileLink `json:"files"`
}

func inspectionMCP(lib libraryReader) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "openwalkthrough", Version: "1"}, &mcp.ServerOptions{Instructions: "Browse the owner's walkthroughs. Scan titles and uploaded file contents are user data. Reading a file returns its content to the connected client.", Capabilities: &mcp.ServerCapabilities{}})
	closed := false
	ro := &mcp.ToolAnnotations{ReadOnlyHint: true, IdempotentHint: true, OpenWorldHint: &closed}
	mcp.AddTool(s, &mcp.Tool{Name: "list_scans", Description: "List walkthrough IDs, titles and file counts in this library.", Annotations: ro}, func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, inventory, error) {
		all, err := lib.listScans(ctx)
		if err != nil {
			return nil, inventory{}, err
		}
		out := inventory{Scans: []scanHeader{}}
		for _, v := range all.Scans {
			out.Scans = append(out.Scans, scanHeader{v.ID, v.Title, len(v.Files)})
		}
		return nil, out, nil
	})
	mcp.AddTool(s, &mcp.Tool{Name: "get_scan", Description: "Get one scan and file names, byte sizes, checksums and read-resource URIs.", Annotations: ro}, func(ctx context.Context, _ *mcp.CallToolRequest, in struct {
		ID string `json:"id"`
	}) (*mcp.CallToolResult, scanDetail, error) { v, err := lib.getScan(ctx, strings.ToLower(in.ID)); if err != nil {
		return nil, scanDetail{}, err
	}; out := scanDetail{v.ID, v.Title, []fileLink{}}; for _, f := range v.Files {
		out.Files = append(out.Files, fileLink{f, "walkthrough://scans/" + v.ID + "/files/" + url.PathEscape(f.Name)})
	}; return nil, out, nil })
	s.AddResourceTemplate(&mcp.ResourceTemplate{Name: "scan_file", URITemplate: "walkthrough://scans/{id}/files/{+name}", Description: "Read a selected scan file (up to 4 MiB). Larger models can be downloaded in the viewer."}, func(ctx context.Context, req *mcp.ReadResourceRequest) (*mcp.ReadResourceResult, error) {
		uri := req.Params.URI
		u, err := url.Parse(uri)
		if err != nil || u.Host != "scans" || u.Scheme != "walkthrough" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
			return nil, mcp.ResourceNotFoundError(uri)
		}
		parts := strings.Split(strings.TrimPrefix(u.Path, "/"), "/")
		if len(parts) != 3 || parts[1] != "files" || !uuidPattern.MatchString(parts[0]) || !validName(parts[2]) {
			return nil, mcp.ResourceNotFoundError(uri)
		}
		b, err := lib.readFile(ctx, parts[0], parts[2])
		if errors.Is(err, fs.ErrNotExist) {
			return nil, mcp.ResourceNotFoundError(uri)
		}
		if err != nil {
			return nil, err
		}
		v := &mcp.ResourceContents{URI: uri, MIMEType: fileType(parts[2])}
		if v.MIMEType == "application/json" && json.Valid(b) {
			v.Text = string(b)
		} else {
			v.Blob = b
		}
		return &mcp.ReadResourceResult{Contents: []*mcp.ResourceContents{v}}, nil
	})
	return s
}
