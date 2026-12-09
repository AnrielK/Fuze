// Torrentový engine pro Fuze: knihovna (c-archive) s místním HTTP serverem.
// Swift zavolá TorrentStart(dir) a dostane port; přehrávač pak čte video z
// http://127.0.0.1:<port>/stream/<infohash>?idx=…&name=…&s=…&e=…&tr=…
// Stahuje se jen to, co přehrávač čte (+ předčítání), nic se neseeduje.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/anacrolix/torrent"
)

var (
	mu       sync.Mutex
	client   *torrent.Client
	listener net.Listener
	port     int
	active   = map[string]*torrent.Torrent{}
)

var videoExt = map[string]bool{".mkv": true, ".mp4": true, ".m4v": true, ".avi": true, ".mov": true,
	".ts": true, ".m2ts": true, ".wmv": true, ".webm": true, ".mpg": true, ".mpeg": true}

//export TorrentStart
func TorrentStart(dir *C.char) C.int {
	mu.Lock()
	defer mu.Unlock()
	if client != nil {
		return C.int(port)
	}
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = C.GoString(dir)
	cfg.Seed = false
	cfg.NoUpload = true
	cfg.ListenPort = 0
	c, err := torrent.NewClient(cfg)
	if err != nil {
		return -1
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		c.Close()
		return -1
	}
	client, listener = c, l
	port = l.Addr().(*net.TCPAddr).Port
	mux := http.NewServeMux()
	mux.HandleFunc("/stream/", serveStream)
	mux.HandleFunc("/status/", serveStatus)
	go http.Serve(l, mux)
	return C.int(port)
}

//export TorrentStop
func TorrentStop() {
	mu.Lock()
	defer mu.Unlock()
	if client == nil {
		return
	}
	listener.Close()
	client.Close()
	client, listener, port = nil, nil, 0
	active = map[string]*torrent.Torrent{}
}

// TorrentDropAll zastaví všechny torrenty (po zavření přehrávače).
//
//export TorrentDropAll
func TorrentDropAll() {
	mu.Lock()
	defer mu.Unlock()
	for hash, t := range active {
		t.Drop()
		delete(active, hash)
	}
}

// TorrentStatus vrátí JSON se stavem (uvolní se přes free()).
//
//export TorrentStatus
func TorrentStatus(hash *C.char) *C.char {
	return C.CString(statusJSON(strings.ToLower(C.GoString(hash))))
}

func statusJSON(hash string) string {
	mu.Lock()
	t := active[hash]
	mu.Unlock()
	if t == nil {
		return `{"state":"none"}`
	}
	stats := t.Stats()
	state := "metadata"
	name := ""
	select {
	case <-t.GotInfo():
		state = "ready"
		name = t.Name()
	default:
	}
	out, _ := json.Marshal(map[string]any{
		"state": state,
		"name":  name,
		"peers": stats.ActivePeers,
		"seeds": stats.ConnectedSeeders,
		"bytes": stats.BytesReadData.Int64(),
	})
	return string(out)
}

func serveStatus(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprint(w, statusJSON(strings.ToLower(path.Base(r.URL.Path))))
}

func addTorrent(hash string, trackers []string) (*torrent.Torrent, error) {
	mu.Lock()
	defer mu.Unlock()
	if client == nil {
		return nil, fmt.Errorf("engine neběží")
	}
	if t := active[hash]; t != nil {
		return t, nil
	}
	// Jeden film naráz: předchozí torrenty se zastaví (paměť, data).
	for h, old := range active {
		old.Drop()
		delete(active, h)
	}
	magnet := "magnet:?xt=urn:btih:" + hash
	for _, tr := range trackers {
		magnet += "&tr=" + url.QueryEscape(tr)
	}
	t, err := client.AddMagnet(magnet)
	if err != nil {
		return nil, err
	}
	active[hash] = t
	return t, nil
}

var nonAlnum = regexp.MustCompile(`[^a-z0-9]`)

func normalize(s string) string { return nonAlnum.ReplaceAllString(strings.ToLower(s), "") }

// Soubor: podle indexu z doplňku, názvu, SxxEyy, jinak největší video.
func pickFile(t *torrent.Torrent, q url.Values) *torrent.File {
	files := t.Files()
	if idx, err := strconv.Atoi(q.Get("idx")); err == nil && idx >= 0 && idx < len(files) {
		if videoExt[strings.ToLower(path.Ext(files[idx].Path()))] {
			return files[idx]
		}
	}
	var videos []*torrent.File
	for _, f := range files {
		p := strings.ToLower(f.Path())
		if videoExt[path.Ext(p)] && !strings.Contains(p, "sample") {
			videos = append(videos, f)
		}
	}
	sort.Slice(videos, func(i, j int) bool { return videos[i].Length() > videos[j].Length() })
	if name := q.Get("name"); name != "" {
		target := normalize(path.Base(name))
		for _, f := range videos {
			if normalize(path.Base(f.Path())) == target {
				return f
			}
		}
	}
	if s, e := q.Get("s"), q.Get("e"); s != "" && e != "" {
		si, _ := strconv.Atoi(s)
		ei, _ := strconv.Atoi(e)
		patterns := []string{fmt.Sprintf("s%02de%02d", si, ei), fmt.Sprintf("%dx%02d", si, ei)}
		for _, f := range videos {
			p := strings.ToLower(f.Path())
			for _, pat := range patterns {
				if strings.Contains(p, pat) {
					return f
				}
			}
		}
	}
	if len(videos) > 0 {
		return videos[0]
	}
	return nil
}

func serveStream(w http.ResponseWriter, r *http.Request) {
	hash := strings.ToLower(path.Base(r.URL.Path))
	q := r.URL.Query()
	t, err := addTorrent(hash, q["tr"])
	if err != nil {
		http.Error(w, err.Error(), http.StatusServiceUnavailable)
		return
	}
	select {
	case <-t.GotInfo():
	case <-time.After(90 * time.Second):
		http.Error(w, "torrent: nepodařilo se získat informace (žádní peeři)", http.StatusGatewayTimeout)
		return
	case <-r.Context().Done():
		return
	}
	f := pickFile(t, q)
	if f == nil {
		http.Error(w, "torrent: žádné video", http.StatusNotFound)
		return
	}
	reader := f.NewReader()
	defer reader.Close()
	reader.SetResponsive()
	reader.SetReadahead(32 << 20)
	w.Header().Set("Content-Type", "video/x-matroska")
	http.ServeContent(w, r, path.Base(f.Path()), time.Time{}, reader)
}

func main() {}

var _ = unsafe.Pointer(nil)
