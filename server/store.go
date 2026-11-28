package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"

	"github.com/gofrs/flock"
)

type fileInfo struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}
type scan struct {
	ID    string     `json:"id"`
	Title string     `json:"title"`
	Files []fileInfo `json:"files"`
}
type scanList struct {
	Scans []scan `json:"scans"`
}
type createInput struct {
	ID    string `json:"id,omitempty"`
	Title string `json:"title"`
}

var (
	uuidPattern   = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	digestPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)
	errInvalid    = errors.New("invalid identifier, title or filename")
	errConflict   = errors.New("name already exists with different content")
	errStale      = errors.New("file version has changed")
)

func validName(name string) bool {
	return len(name) <= 240 && utf8.ValidString(name) && name != "" && !strings.HasPrefix(name, ".") && !strings.HasSuffix(name, ".") && strings.TrimSpace(name) == name && !strings.ContainsAny(name, `\/:*?"<>|`) && strings.IndexFunc(name, unicode.IsControl) == -1
}
func newID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:]), nil
}

// Sync the directory entry as well as the temporary file. Windows does not
// support syncing a directory handle with os.File.Sync.
func syncDirectory(dir string) error {
	if runtime.GOOS == "windows" {
		return nil
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

// Only server-generated UUIDs and digests become filesystem components. User file
// names stay in manifests. Readers see the old or the new complete manifest.
type store struct {
	dir  string
	mu   sync.RWMutex
	lock *flock.Flock
}

func openStore(dir string) (*store, error) {
	dir, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	for _, child := range []string{"scans", "objects", "staging"} {
		if err = os.MkdirAll(filepath.Join(dir, child), 0700); err != nil {
			return nil, err
		}
	}
	lock := flock.New(filepath.Join(dir, ".writer.lock"))
	ok, err := lock.TryLock()
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, errors.New("another library server is using this data directory")
	}
	// Only discarded uploads and manifests can reside here after a process exit.
	items, err := os.ReadDir(filepath.Join(dir, "staging"))
	if err == nil {
		for _, entry := range items {
			if !entry.IsDir() {
				err = os.Remove(filepath.Join(dir, "staging", entry.Name()))
				if err != nil {
					break
				}
			}
		}
	}
	if err != nil {
		_ = lock.Unlock()
		return nil, err
	}
	return &store{dir: dir, lock: lock}, nil
}
func (s *store) close() error { return s.lock.Unlock() }
func (s *store) readScan(id string) (scan, error) {
	if !uuidPattern.MatchString(id) {
		return scan{}, errInvalid
	}
	b, err := os.ReadFile(filepath.Join(s.dir, "scans", id+".json"))
	if err != nil {
		return scan{}, err
	}
	var v scan
	if err = json.Unmarshal(b, &v); err != nil {
		return scan{}, err
	}
	if v.ID != id || v.Files == nil {
		return scan{}, errors.New("invalid saved manifest")
	}
	return v, nil
}
func (s *store) get(id string) (scan, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.readScan(id)
}
func (s *store) list() (scanList, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	list := scanList{Scans: []scan{}}
	entries, err := os.ReadDir(filepath.Join(s.dir, "scans"))
	if err != nil {
		return list, err
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		v, err := s.readScan(strings.TrimSuffix(entry.Name(), ".json"))
		if err != nil {
			return list, err
		}
		list.Scans = append(list.Scans, v)
	}
	return list, nil
}
func (s *store) save(v scan) error {
	f, err := os.CreateTemp(filepath.Join(s.dir, "staging"), "manifest-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err = json.NewEncoder(f).Encode(v); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	dir := filepath.Join(s.dir, "scans")
	if err := os.Rename(f.Name(), filepath.Join(dir, v.ID+".json")); err != nil {
		return err
	}
	return syncDirectory(dir)
}
func (s *store) create(in createInput) (scan, bool, error) {
	title := strings.TrimSpace(in.Title)
	if title == "" || len(title) > 512 || strings.IndexFunc(title, unicode.IsControl) != -1 {
		return scan{}, false, errInvalid
	}
	id := strings.ToLower(in.ID)
	if id == "" {
		var err error
		id, err = newID()
		if err != nil {
			return scan{}, false, err
		}
	}
	if !uuidPattern.MatchString(id) {
		return scan{}, false, errInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	existing, err := s.readScan(id)
	if err == nil {
		if existing.Title != title {
			return scan{}, false, errConflict
		}
		return existing, false, nil
	}
	if !errors.Is(err, fs.ErrNotExist) {
		return scan{}, false, err
	}
	v := scan{ID: id, Title: title, Files: []fileInfo{}}
	return v, true, s.save(v)
}
func findFile(v scan, name string) (fileInfo, bool) {
	for _, f := range v.Files {
		if f.Name == name {
			return f, true
		}
	}
	return fileInfo{}, false
}
func etag(f fileInfo) string { return `"` + f.SHA256 + `"` }
func (s *store) put(id, name string, src io.Reader, ifMatch string, ifAbsent bool) (fileInfo, bool, error) {
	if !validName(name) {
		return fileInfo{}, false, errInvalid
	}
	if _, err := s.get(id); err != nil {
		return fileInfo{}, false, err
	}
	f, err := os.CreateTemp(filepath.Join(s.dir, "staging"), "upload-")
	if err != nil {
		return fileInfo{}, false, err
	}
	defer os.Remove(f.Name())
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), src)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return fileInfo{}, false, err
	}
	if closeErr != nil {
		return fileInfo{}, false, closeErr
	}
	info := fileInfo{name, n, hex.EncodeToString(h.Sum(nil))}
	s.mu.Lock()
	defer s.mu.Unlock()
	v, err := s.readScan(id)
	if err != nil {
		return fileInfo{}, false, err
	}
	old, exists := findFile(v, name)
	if (ifAbsent && exists) || (ifMatch != "" && (!exists || ifMatch != etag(old))) {
		return fileInfo{}, false, errStale
	}
	if exists {
		if old.SHA256 == info.SHA256 {
			return old, false, nil
		}
		if ifMatch == "" {
			return fileInfo{}, false, errConflict
		}
	}
	dest := filepath.Join(s.dir, "objects", info.SHA256)
	if _, err = os.Stat(dest); errors.Is(err, fs.ErrNotExist) {
		err = os.Rename(f.Name(), dest)
		if err == nil {
			err = syncDirectory(filepath.Dir(dest))
		}
	}
	if err != nil {
		return fileInfo{}, false, err
	}
	if exists {
		for i := range v.Files {
			if v.Files[i].Name == name {
				v.Files[i] = info
				break
			}
		}
	} else {
		v.Files = append(v.Files, info)
		sort.Slice(v.Files, func(i, j int) bool { return v.Files[i].Name < v.Files[j].Name })
	}
	return info, !exists, s.save(v)
}
func (s *store) openFile(id, name string) (*os.File, fileInfo, error) {
	if !validName(name) {
		return nil, fileInfo{}, errInvalid
	}
	v, err := s.get(id)
	if err != nil {
		return nil, fileInfo{}, err
	}
	f, ok := findFile(v, name)
	if !ok {
		return nil, fileInfo{}, fs.ErrNotExist
	}
	if !digestPattern.MatchString(f.SHA256) {
		return nil, fileInfo{}, errors.New("invalid stored digest")
	}
	reader, err := os.Open(filepath.Join(s.dir, "objects", f.SHA256))
	return reader, f, err
}
