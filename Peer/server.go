package main

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

type peerInfo struct {
	Name        string `json:"name"`
	OS          string `json:"os"`
	Arch        string `json:"arch"`
	Protocol    int    `json:"protocol"`
	Fingerprint string `json:"fingerprint"`
}

type remoteSourceItem struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Kind        string `json:"kind"` // "share" or "snapshot"
	FileName    string `json:"file_name,omitempty"`
	Size        int64  `json:"size,omitempty"`
	Modified    int64  `json:"modified,omitempty"`
	CanLiveScan bool   `json:"can_live_scan"`
}

type pairRequest struct {
	Code        string `json:"code"`
	Name        string `json:"name"`
	Fingerprint string `json:"fingerprint"`
}

type pairResponse struct {
	Name        string `json:"name"`
	Fingerprint string `json:"fingerprint"`
	OS          string `json:"os"`
	Protocol    int    `json:"protocol"`
}

type scanRequest struct {
	ShareID string `json:"share_id"`
	Top     int    `json:"top"`
}

type peerServer struct {
	store       peerStore
	id          identity
	snapshotDir string
	mu          sync.Mutex
	pairMu      sync.Mutex
	startedAt   time.Time
}

func (ps *peerServer) verifyClientCert(rawCerts [][]byte, _ [][]*x509.Certificate) error {
	if len(rawCerts) == 0 {
		return errors.New("client certificate required")
	}
	fp := certFingerprint(rawCerts[0])
	if !ps.store.isPeerTrusted(fp) {
		return errors.New("unpaired peer certificate")
	}
	return nil
}

func (ps *peerServer) tlsConfig() *tls.Config {
	return &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{ps.id.Cert},
		// RequestClientCert lets /v1/pair receive the client cert for pinning while
		// every other handler strictly enforces mTLS via requirePairedClient().
		ClientAuth: tls.RequestClientCert,
	}
}

func (ps *peerServer) requirePaired(r *http.Request) (string, bool) {
	if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 {
		return "", false
	}
	fp := certFingerprint(r.TLS.PeerCertificates[0].Raw)
	if !ps.store.isPeerTrusted(fp) {
		return "", false
	}
	return fp, true
}

func (ps *peerServer) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/pair", ps.handlePair)
	mux.HandleFunc("/v1/info", ps.handleInfo)
	mux.HandleFunc("/v1/sources", ps.handleSources)
	mux.HandleFunc("/v1/snapshots/", ps.handleSnapshot)
	mux.HandleFunc("/v1/shares/", ps.handleShareSnapshot)
	mux.HandleFunc("/v1/scan", ps.handleScan)
	return mux
}

func writeJSONResp(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (ps *peerServer) handlePair(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	ps.pairMu.Lock()
	defer ps.pairMu.Unlock()
	if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "client certificate required"})
		return
	}
	var req pairRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "invalid request"})
		return
	}
	certFP := certFingerprint(r.TLS.PeerCertificates[0].Raw)
	if req.Fingerprint != "" && subtle.ConstantTimeCompare([]byte(strings.ToLower(req.Fingerprint)), []byte(certFP)) != 1 {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "fingerprint mismatch"})
		return
	}
	if err := ps.store.verifyAndConsumePairCode(req.Code); err != nil {
		writeJSONResp(w, http.StatusForbidden, map[string]string{"error": err.Error()})
		return
	}
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	if err := ps.store.upsertPeer(pairedPeer{
		ID:      certFP,
		Name:    req.Name,
		Address: host,
	}); err != nil {
		writeJSONResp(w, http.StatusInternalServerError, map[string]string{"error": "failed to save peer"})
		return
	}
	writeJSONResp(w, http.StatusOK, pairResponse{
		Name:        ps.id.Name,
		Fingerprint: ps.id.Fingerprint,
		OS:          runtime.GOOS,
		Protocol:    protocolVersion,
	})
}

func (ps *peerServer) handleInfo(w http.ResponseWriter, r *http.Request) {
	if _, ok := ps.requirePaired(r); !ok {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "pairing required"})
		return
	}
	if r.Method != http.MethodGet {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	writeJSONResp(w, http.StatusOK, peerInfo{
		Name:        ps.id.Name,
		OS:          runtime.GOOS,
		Arch:        runtime.GOARCH,
		Protocol:    protocolVersion,
		Fingerprint: ps.id.Fingerprint,
	})
}

func (ps *peerServer) handleSources(w http.ResponseWriter, r *http.Request) {
	if _, ok := ps.requirePaired(r); !ok {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "pairing required"})
		return
	}
	if r.Method != http.MethodGet {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	shares, err := ps.store.loadShares()
	if err != nil {
		writeJSONResp(w, http.StatusInternalServerError, map[string]string{"error": "could not load shares"})
		return
	}
	items := make([]remoteSourceItem, 0, len(shares))
	for _, sh := range shares {
		items = append(items, remoteSourceItem{
			ID:          sh.ID,
			Name:        sh.Name,
			Kind:        "share",
			CanLiveScan: true,
		})
	}
	if ps.snapshotDir != "" {
		entries, _ := os.ReadDir(ps.snapshotDir)
		for _, ent := range entries {
			if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".disklens") {
				continue
			}
			info, ierr := ent.Info()
			if ierr != nil || !info.Mode().IsRegular() {
				continue
			}
			items = append(items, remoteSourceItem{
				ID:          shareIDForPath("snap:" + ent.Name()),
				Name:        strings.TrimSuffix(ent.Name(), ".disklens"),
				Kind:        "snapshot",
				FileName:    ent.Name(),
				Size:        info.Size(),
				Modified:    info.ModTime().Unix(),
				CanLiveScan: false,
			})
		}
	}
	writeJSONResp(w, http.StatusOK, map[string]any{"sources": items})
}

func (ps *peerServer) handleSnapshot(w http.ResponseWriter, r *http.Request) {
	if _, ok := ps.requirePaired(r); !ok {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "pairing required"})
		return
	}
	if r.Method != http.MethodGet {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	if ps.snapshotDir == "" {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "snapshot not found"})
		return
	}
	id := strings.TrimPrefix(r.URL.Path, "/v1/snapshots/")
	if !validShareID.MatchString(id) {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "invalid snapshot id"})
		return
	}
	entries, err := os.ReadDir(ps.snapshotDir)
	if err != nil {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "snapshot not found"})
		return
	}
	var target string
	var fileName string
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".disklens") {
			continue
		}
		info, ierr := ent.Info()
		if ierr != nil || !info.Mode().IsRegular() {
			continue
		}
		if shareIDForPath("snap:"+ent.Name()) == id {
			target = filepath.Join(ps.snapshotDir, ent.Name())
			fileName = ent.Name()
			break
		}
	}
	if target == "" {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "snapshot not found"})
		return
	}
	f, err := os.Open(target)
	if err != nil {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "snapshot unavailable"})
		return
	}
	defer f.Close()
	if st, serr := f.Stat(); serr != nil || !st.Mode().IsRegular() {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "snapshot unavailable"})
		return
	}
	w.Header().Set("Content-Type", "application/gzip")
	w.Header().Set("X-DiskLens-Filename", fileName)
	w.WriteHeader(http.StatusOK)
	gz := gzip.NewWriter(w)
	_, _ = io.Copy(gz, f)
	_ = gz.Close()
}

func (ps *peerServer) handleShareSnapshot(w http.ResponseWriter, r *http.Request) {
	if _, ok := ps.requirePaired(r); !ok {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "pairing required"})
		return
	}
	if r.Method != http.MethodGet {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	rest := strings.TrimPrefix(r.URL.Path, "/v1/shares/")
	if !strings.HasSuffix(rest, "/snapshot") {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "not found"})
		return
	}
	shareID := strings.TrimSuffix(rest, "/snapshot")
	if !validShareID.MatchString(shareID) {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "invalid share id"})
		return
	}
	shares, err := ps.store.loadShares()
	if err != nil {
		writeJSONResp(w, http.StatusInternalServerError, map[string]string{"error": "could not load shares"})
		return
	}
	var selected *shareEntry
	for i := range shares {
		if shares[i].ID == shareID {
			selected = &shares[i]
			break
		}
	}
	if selected == nil {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "share not found"})
		return
	}
	fileName := snapshotIDForShare(ps.id.Fingerprint, selected.ID)[:16] + ".disklens"
	w.Header().Set("Content-Type", "application/gzip")
	w.Header().Set("X-DiskLens-Filename", fileName)
	w.WriteHeader(http.StatusOK)
	gz := gzip.NewWriter(w)
	_ = streamShareSnapshot(r.Context(), ps.id, *selected, gz)
	_ = gz.Close()
}

func (ps *peerServer) handleScan(w http.ResponseWriter, r *http.Request) {
	if _, ok := ps.requirePaired(r); !ok {
		writeJSONResp(w, http.StatusUnauthorized, map[string]string{"error": "pairing required"})
		return
	}
	if r.Method != http.MethodPost {
		writeJSONResp(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req scanRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "invalid scan request"})
		return
	}
	if !validShareID.MatchString(req.ShareID) {
		writeJSONResp(w, http.StatusBadRequest, map[string]string{"error": "invalid share id"})
		return
	}
	shares, err := ps.store.loadShares()
	if err != nil {
		writeJSONResp(w, http.StatusInternalServerError, map[string]string{"error": "could not load shares"})
		return
	}
	var selected *shareEntry
	for i := range shares {
		if shares[i].ID == req.ShareID {
			selected = &shares[i]
			break
		}
	}
	if selected == nil {
		writeJSONResp(w, http.StatusNotFound, map[string]string{"error": "share not found"})
		return
	}
	top := req.Top
	if top <= 0 {
		top = 100
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	useGzip := strings.Contains(strings.ToLower(r.Header.Get("Accept-Encoding")), "gzip")
	var outWriter io.Writer = w
	var gzWriter *gzip.Writer
	if useGzip {
		w.Header().Set("Content-Encoding", "gzip")
		gzWriter = gzip.NewWriter(w)
		outWriter = gzWriter
		defer gzWriter.Close()
	}
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	var writeMu sync.Mutex
	emit := func(ev scanEvent) {
		data, merr := json.Marshal(ev)
		if merr != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = outWriter.Write(append(data, '\n'))
		if gzWriter != nil {
			_ = gzWriter.Flush()
		}
		if flusher != nil {
			flusher.Flush()
		}
	}
	report, err := runReadOnlyScanStreaming(r.Context(), *selected, top, func(files, folders int, bytes int64, cur string) {
		emit(scanEvent{
			Type:    "progress",
			Files:   files,
			Folders: folders,
			Bytes:   bytes,
			Path:    cur,
		})
	}, func(folder scanFolderUpdate) {
		emit(scanEvent{
			Type:   "folder",
			Folder: &folder,
		})
	})
	if err != nil {
		emit(scanEvent{Type: "error", Error: err.Error()})
		return
	}
	emit(scanEvent{Type: "result", Result: report})
}

func clientTLS(id identity, expectedFP string) *tls.Config {
	return &tls.Config{
		MinVersion:         tls.VersionTLS13,
		Certificates:       []tls.Certificate{id.Cert},
		InsecureSkipVerify: true, // We pin the peer cert SHA-256 fingerprint explicitly below.
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("server presented no certificate")
			}
			if expectedFP == "" {
				return nil // pairing handshake validates out-of-band code and pins immediately
			}
			got := certFingerprint(rawCerts[0])
			if subtle.ConstantTimeCompare([]byte(got), []byte(strings.ToLower(expectedFP))) != 1 {
				return errors.New("server certificate fingerprint mismatch")
			}
			return nil
		},
	}
}

func ensurePort(addr string) string {
	addr = strings.TrimSpace(addr)
	if addr == "" {
		return addr
	}
	if _, _, err := net.SplitHostPort(addr); err == nil {
		return addr
	}
	// Strip surrounding brackets if a bare bracketed IPv6 address was passed.
	bare := strings.TrimSuffix(strings.TrimPrefix(addr, "["), "]")
	return net.JoinHostPort(bare, strings.TrimPrefix(defaultListen, ":"))
}

func pairWithPeer(ctx context.Context, store peerStore, addr, code, label string) (pairedPeer, error) {
	id, err := store.ensureIdentity()
	if err != nil {
		return pairedPeer{}, err
	}
	addr = ensurePort(addr)
	var serverFP string
	tcfg := &tls.Config{
		MinVersion:         tls.VersionTLS13,
		Certificates:       []tls.Certificate{id.Cert},
		InsecureSkipVerify: true,
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("server presented no certificate")
			}
			serverFP = certFingerprint(rawCerts[0])
			return nil
		},
	}
	client := &http.Client{
		Timeout:   15 * time.Second,
		Transport: &http.Transport{TLSClientConfig: tcfg},
	}
	payload, _ := json.Marshal(pairRequest{
		Code:        code,
		Name:        id.Name,
		Fingerprint: id.Fingerprint,
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+addr+"/v1/pair", bytes.NewReader(payload))
	if err != nil {
		return pairedPeer{}, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return pairedPeer{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		var er struct{ Error string }
		_ = json.NewDecoder(resp.Body).Decode(&er)
		if er.Error == "" {
			er.Error = resp.Status
		}
		return pairedPeer{}, errors.New(er.Error)
	}
	var pr pairResponse
	if err := json.NewDecoder(resp.Body).Decode(&pr); err != nil {
		return pairedPeer{}, err
	}
	if serverFP == "" || subtle.ConstantTimeCompare([]byte(strings.ToLower(pr.Fingerprint)), []byte(serverFP)) != 1 {
		return pairedPeer{}, errors.New("server fingerprint mismatch during pairing")
	}
	name := strings.TrimSpace(label)
	if name == "" {
		name = pr.Name
	}
	peer := pairedPeer{ID: serverFP, Name: name, Address: addr}
	if err := store.upsertPeer(peer); err != nil {
		return pairedPeer{}, err
	}
	return peer, nil
}

func peerClientWithTimeout(store peerStore, target string, timeout time.Duration) (*http.Client, pairedPeer, error) {
	id, err := store.ensureIdentity()
	if err != nil {
		return nil, pairedPeer{}, err
	}
	peer, ok, err := store.findPeer(target)
	if err != nil {
		return nil, pairedPeer{}, err
	}
	if !ok {
		return nil, pairedPeer{}, errors.New("peer is not paired")
	}
	client := &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			TLSClientConfig:       clientTLS(id, peer.ID),
			ResponseHeaderTimeout: 30 * time.Second,
			DisableCompression:    true,
		},
	}
	return client, peer, nil
}

func peerClient(store peerStore, target string) (*http.Client, pairedPeer, error) {
	return peerClientWithTimeout(store, target, 0)
}

func fetchRemoteSources(ctx context.Context, store peerStore, target string) ([]remoteSourceItem, error) {
	client, peer, err := peerClientWithTimeout(store, target, 30*time.Second)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+ensurePort(peer.Address)+"/v1/sources", nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("remote peer returned %s", resp.Status)
	}
	var payload struct {
		Sources []remoteSourceItem `json:"sources"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&payload); err != nil {
		return nil, err
	}
	return payload.Sources, nil
}

const maxPulledSnapshotBytes int64 = 512 * 1024 * 1024

func downloadSnapshotFile(ctx context.Context, client *http.Client, urlStr, dst string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, urlStr, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("snapshot returned %s", resp.Status)
	}
	gz, err := gzip.NewReader(resp.Body)
	if err != nil {
		return err
	}
	defer gz.Close()

	dir := filepath.Dir(dst)
	tmp, err := os.CreateTemp(dir, ".disklens-pull-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	written, err := io.Copy(tmp, io.LimitReader(gz, maxPulledSnapshotBytes+1))
	if err != nil {
		_ = tmp.Close()
		return err
	}
	if written > maxPulledSnapshotBytes {
		_ = tmp.Close()
		return fmt.Errorf("snapshot exceeds %d MB limit", maxPulledSnapshotBytes/(1024*1024))
	}
	if err := gz.Close(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, dst); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func pullSnapshots(ctx context.Context, store peerStore, target, outDir string) ([]string, error) {
	return pullSnapshotsWithOptions(ctx, store, target, outDir, false)
}

func pullSnapshotsWithOptions(ctx context.Context, store peerStore, target, outDir string, includeLive bool) ([]string, error) {
	items, err := fetchRemoteSources(ctx, store, target)
	if err != nil {
		return nil, err
	}
	client, peer, err := peerClientWithTimeout(store, target, 10*time.Minute)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(outDir, 0o700); err != nil {
		return nil, err
	}
	var downloaded []string
	for _, it := range items {
		if it.Kind != "snapshot" || it.FileName == "" {
			continue
		}
		safeName := filepath.Base(it.FileName)
		if !strings.HasSuffix(safeName, ".disklens") || safeName == "." || strings.Contains(safeName, "..") {
			continue
		}
		dst := filepath.Join(outDir, peer.ID[:8]+"-"+safeName)
		if err := downloadSnapshotFile(ctx, client, "https://"+ensurePort(peer.Address)+"/v1/snapshots/"+it.ID, dst); err != nil {
			return nil, fmt.Errorf("snapshot %s: %w", safeName, err)
		}
		downloaded = append(downloaded, dst)
	}
	if includeLive || len(downloaded) == 0 {
		for _, it := range items {
			if it.Kind != "share" || !validShareID.MatchString(it.ID) {
				continue
			}
			dst := filepath.Join(outDir, peer.ID[:8]+"-live-"+it.ID[:12]+".disklens")
			if err := downloadSnapshotFile(ctx, client, "https://"+ensurePort(peer.Address)+"/v1/shares/"+it.ID+"/snapshot", dst); err != nil {
				return nil, fmt.Errorf("live share %s: %w", it.Name, err)
			}
			downloaded = append(downloaded, dst)
		}
	}
	return downloaded, nil
}

func streamRemoteScan(ctx context.Context, store peerStore, target, shareID string, top int, out io.Writer) error {
	client, peer, err := peerClient(store, target)
	if err != nil {
		return err
	}
	body, _ := json.Marshal(scanRequest{ShareID: shareID, Top: top})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+ensurePort(peer.Address)+"/v1/scan", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept-Encoding", "gzip")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		var er struct{ Error string }
		_ = json.NewDecoder(resp.Body).Decode(&er)
		if er.Error == "" {
			er.Error = resp.Status
		}
		return errors.New(er.Error)
	}
	var reader io.Reader = resp.Body
	if strings.EqualFold(resp.Header.Get("Content-Encoding"), "gzip") {
		gz, gerr := gzip.NewReader(resp.Body)
		if gerr != nil {
			return gerr
		}
		defer gz.Close()
		reader = gz
	}
	sc := bufio.NewScanner(reader)
	sc.Buffer(make([]byte, 64*1024), 64*1024*1024)
	for sc.Scan() {
		if _, err := out.Write(append(sc.Bytes(), '\n')); err != nil {
			return err
		}
	}
	return sc.Err()
}
