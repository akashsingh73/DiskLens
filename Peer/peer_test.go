package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTailscaleStatusParsing(t *testing.T) {
	sample := `{
		"BackendState": "Running",
		"Self": {"ID":"n1","HostName":"macbook","DNSName":"macbook.tail.ts.net.","TailscaleIPs":["100.64.0.1","fd7a::1"],"OS":"macOS","Online":true},
		"Peer": {
			"p1": {"ID":"n2","HostName":"lenovo","DNSName":"lenovo.tail.ts.net.","TailscaleIPs":["100.64.0.2"],"OS":"linux","Online":true},
			"p2": {"ID":"n3","HostName":"nas","DNSName":"nas.tail.ts.net.","TailscaleIPs":["100.64.0.3"],"OS":"linux","Online":false}
		}
	}`
	res := parseTailscaleStatus([]byte(sample))
	if !res.Available || len(res.Peers) != 3 {
		t.Fatalf("unexpected parse result: %+v", res)
	}
	if !res.Peers[0].IsSelf || res.Peers[0].IP != "100.64.0.1" || res.Peers[0].DNSName != "macbook.tail.ts.net" {
		t.Fatalf("unexpected self peer: %+v", res.Peers[0])
	}
	if !res.Peers[1].Online || res.Peers[1].HostName != "lenovo" {
		t.Fatalf("expected online peer lenovo second, got %+v", res.Peers[1])
	}
	if res.Peers[2].Online || res.Peers[2].HostName != "nas" {
		t.Fatalf("expected offline peer nas last, got %+v", res.Peers[2])
	}
	stopped := parseTailscaleStatus([]byte(`{"BackendState":"Stopped"}`))
	if stopped.Available {
		t.Fatal("stopped backend should not be available")
	}
}

func TestVirtualTwoPeerEndToEnd(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	// Create two completely isolated virtual peers: serverA and clientB.
	dirA := t.TempDir()
	dirB := t.TempDir()
	snapDir := t.TempDir()
	shareRoot := t.TempDir()

	// Populate a synthetic shared directory with nested files, a hard link, and a symlink.
	if err := os.MkdirAll(filepath.Join(shareRoot, "Photos", "2026"), 0o755); err != nil {
		t.Fatal(err)
	}
	aFile := filepath.Join(shareRoot, "Photos", "2026", "raw.dng")
	bFile := filepath.Join(shareRoot, "notes.txt")
	linkFile := filepath.Join(shareRoot, "Photos", "2026", "raw-hardlink.dng")
	if err := os.WriteFile(aFile, bytes.Repeat([]byte("A"), 8192), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bFile, []byte("hello world"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(aFile, linkFile); err != nil {
		t.Fatal(err)
	}
	_ = os.Symlink("/etc/passwd", filepath.Join(shareRoot, "escape-link"))

	// Seed a synthetic snapshot file for snapshot pull test.
	snapPayload := "{\"format\":1}\nEND 0 e3b0c442\n"
	if err := os.WriteFile(filepath.Join(snapDir, "archive.disklens"), []byte(snapPayload), 0o600); err != nil {
		t.Fatal(err)
	}

	storeA, err := openPeerStore(dirA)
	if err != nil {
		t.Fatal(err)
	}
	storeB, err := openPeerStore(dirB)
	if err != nil {
		t.Fatal(err)
	}
	idA, err := storeA.ensureIdentity()
	if err != nil {
		t.Fatal(err)
	}
	idB, err := storeB.ensureIdentity()
	if err != nil {
		t.Fatal(err)
	}
	sh, err := storeA.addShare("Lab Archive", shareRoot)
	if err != nil {
		t.Fatal(err)
	}

	ps := &peerServer{store: storeA, id: idA, snapshotDir: snapDir, startedAt: time.Now()}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: ps.routes(), TLSConfig: ps.tlsConfig()}
	go func() { _ = srv.ServeTLS(ln, "", "") }()
	defer srv.Shutdown(context.Background())
	addr := ln.Addr().String()

	// 1. Unpaired client must be rejected on /v1/sources and /v1/scan.
	unpairedClient := &http.Client{Transport: &http.Transport{TLSClientConfig: clientTLS(idB, idA.Fingerprint)}}
	resp, err := unpairedClient.Get("https://" + addr + "/v1/sources")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unpaired peer, got %d", resp.StatusCode)
	}

	// 2. Wrong pairing code must fail.
	code, _, err := storeA.createPairCode()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pairWithPeer(ctx, storeB, addr, "BAD-CODE", "Server A"); err == nil {
		t.Fatal("wrong pairing code succeeded")
	}

	// 3. Valid single-use pairing code succeeds once.
	peer, err := pairWithPeer(ctx, storeB, addr, code, "Server A")
	if err != nil {
		t.Fatalf("pairing failed: %v", err)
	}
	if peer.ID != idA.Fingerprint {
		t.Fatalf("unexpected server fingerprint: %s", peer.ID)
	}

	// 4. Reusing the consumed pairing code must fail.
	if _, err := pairWithPeer(ctx, storeB, addr, code, "Server A"); err == nil {
		t.Fatal("reused pairing code succeeded")
	}

	// 5. Paired client lists both share and snapshot.
	sources, err := fetchRemoteSources(ctx, storeB, peer.ID)
	if err != nil {
		t.Fatalf("fetchRemoteSources failed: %v", err)
	}
	if len(sources) != 2 {
		t.Fatalf("expected 2 sources (1 share + 1 snapshot), got %+v", sources)
	}

	// 6. Snapshot pull downloads gzipped .disklens accurately.
	pullDir := t.TempDir()
	files, err := pullSnapshots(ctx, storeB, peer.ID, pullDir)
	if err != nil || len(files) != 1 {
		t.Fatalf("pullSnapshots failed: files=%v err=%v", files, err)
	}
	gotSnap, err := os.ReadFile(files[0])
	if err != nil || string(gotSnap) != snapPayload {
		t.Fatalf("snapshot mismatch: %q err=%v", string(gotSnap), err)
	}

	// 7. Path traversal on /v1/snapshots/ must be rejected.
	pClient, _, err := peerClient(storeB, peer.ID)
	if err != nil {
		t.Fatal(err)
	}
	badSnap, err := pClient.Get("https://" + addr + "/v1/snapshots/..%2Fsecret")
	if err != nil {
		t.Fatal(err)
	}
	badSnap.Body.Close()
	if badSnap.StatusCode != http.StatusBadRequest && badSnap.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 400/404 for traversal snapshot request, got %d", badSnap.StatusCode)
	}

	// 8. Live remote scan streams NDJSON and matches exact tree, skipping symlinks & counting hard link once.
	var scanOut bytes.Buffer
	if err := streamRemoteScan(ctx, storeB, peer.ID, sh.ID, 50, &scanOut); err != nil {
		t.Fatalf("streamRemoteScan failed: %v", err)
	}
	rawScan := scanOut.Bytes()
	var report *scanReport
	var sawFolder bool
	sc := bufio.NewScanner(bytes.NewReader(rawScan))
	for sc.Scan() {
		var ev scanEvent
		if err := json.Unmarshal(sc.Bytes(), &ev); err != nil {
			t.Fatalf("invalid NDJSON line %q: %v", sc.Text(), err)
		}
		if ev.Type == "folder" && ev.Folder != nil {
			if ev.Folder.Path == "Photos" || ev.Folder.Path == "Photos/2026" {
				sawFolder = true
			}
		}
		if ev.Type == "result" {
			report = ev.Result
		}
	}
	if report == nil || report.Root == nil {
		t.Fatal("missing final scan result event")
	}
	if report.Root.Files != 3 || report.HardLinkDupes != 1 {
		t.Fatalf("expected 3 files (symlink skipped) and 1 hard-link dupe, got files=%d dupes=%d", report.Root.Files, report.HardLinkDupes)
	}
	if report.Extensions["dng"].Count != 1 || report.Extensions["txt"].Count != 1 {
		t.Fatalf("unexpected extension tallies: %+v", report.Extensions)
	}
	if report.Root.Size != 8192+8192+11 {
		t.Fatalf("unexpected logical size: %d", report.Root.Size)
	}
	// Make sure allocated bytes counted hard link once (should be < logical size).
	if report.Root.Allocated >= report.Root.Size {
		t.Fatalf("expected hard link deduplication in allocated bytes: alloc=%d size=%d", report.Root.Allocated, report.Root.Size)
	}
	// Unknown share_id must be rejected.
	if err := streamRemoteScan(ctx, storeB, peer.ID, "nonexistent", 10, &scanOut); err == nil {
		t.Fatal("unknown share id should fail")
	}
	// Exhaustive attempt rate-limit test.
	_, _, _ = storeA.createPairCode()
	for i := 0; i < maxPairAttempts; i++ {
		if err := storeA.verifyAndConsumePairCode("WRONG"); err == nil {
			t.Fatal("expected wrong code rejection")
		}
	}
	if _, err := os.Stat(storeA.path("pair.json")); !os.IsNotExist(err) {
		t.Fatal("pair.json should be deleted after exhausting attempts")
	}
	if strings.Contains(string(rawScan), "passwd") {
		t.Fatal("symlink target leaked into scan output")
	}

	// 9. Incremental folder events were streamed during /v1/scan.
	if !sawFolder {
		t.Fatal("expected incremental folder events during /v1/scan")
	}

	// 10. Symlink placed inside snapshotDir must NOT be served by /v1/snapshots/.
	evilLink := filepath.Join(snapDir, "evil.disklens")
	if err := os.Symlink("/etc/hosts", evilLink); err == nil {
		evilID := shareIDForPath("snap:evil.disklens")
		evilResp, err := pClient.Get("https://" + addr + "/v1/snapshots/" + evilID)
		if err != nil {
			t.Fatal(err)
		}
		evilResp.Body.Close()
		if evilResp.StatusCode != http.StatusNotFound {
			t.Fatalf("expected 404 for symlinked snapshot, got %d", evilResp.StatusCode)
		}
	}

	// 11. On-demand live share snapshot (v1 .disklens) streams valid JSONL + SHA-256 footer.
	liveDir := t.TempDir()
	liveFiles, err := pullSnapshotsWithOptions(ctx, storeB, peer.ID, liveDir, true)
	if err != nil || len(liveFiles) != 2 {
		t.Fatalf("expected 2 files (1 static + 1 live share snapshot), got %v err=%v", liveFiles, err)
	}
	var livePath string
	for _, p := range liveFiles {
		if strings.Contains(filepath.Base(p), "-live-") {
			livePath = p
		}
	}
	if livePath == "" {
		t.Fatalf("missing live share snapshot in %v", liveFiles)
	}
	rawLive, err := os.ReadFile(livePath)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(string(rawLive), "\n"), "\n")
	if len(lines) < 4 {
		t.Fatalf("unexpected live snapshot line count %d: %s", len(lines), string(rawLive))
	}
	var hdr archiveHeader
	if err := json.Unmarshal([]byte(lines[0]), &hdr); err != nil || hdr.Format != 1 || hdr.ID == "" {
		t.Fatalf("invalid archive header: %s err=%v", lines[0], err)
	}
	h := sha256.New()
	for _, ln := range lines[:len(lines)-1] {
		h.Write([]byte(ln + "\n"))
	}
	expectedFooter := fmt.Sprintf("END %d %s", len(lines)-2, base64.StdEncoding.EncodeToString(h.Sum(nil)))
	if lines[len(lines)-1] != expectedFooter {
		t.Fatalf("live snapshot checksum footer mismatch: got %q want %q", lines[len(lines)-1], expectedFooter)
	}
}

func TestEnsurePortIPv6AndHost(t *testing.T) {
	cases := map[string]string{
		"100.64.0.2":          "100.64.0.2:47821",
		"100.64.0.2:5000":     "100.64.0.2:5000",
		"lenovo.tail.ts.net":  "lenovo.tail.ts.net:47821",
		"fd7a:115c::1":        "[fd7a:115c::1]:47821",
		"[fd7a:115c::1]":      "[fd7a:115c::1]:47821",
		"[fd7a:115c::1]:9999": "[fd7a:115c::1]:9999",
	}
	for in, want := range cases {
		if got := ensurePort(in); got != want {
			t.Fatalf("ensurePort(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestServiceTemplates(t *testing.T) {
	plist := renderLaunchdPlist("/Applications/DiskLens.app/Contents/MacOS/disklens-peer", "/tmp/data & co", ":47821", "/tmp/snaps")
	if !strings.Contains(plist, "local.disklens.peer") || !strings.Contains(plist, "&amp;") || !strings.Contains(plist, "--snapshot-dir") {
		t.Fatalf("unexpected launchd plist:\n%s", plist)
	}
	unit := renderSystemdUnit("/usr/local/bin/disklens-peer", "/home/user/peer data", ":47821", "")
	if !strings.Contains(unit, "ExecStart=") || !strings.Contains(unit, `"/home/user/peer data"`) || !strings.Contains(unit, "tailscaled.service") {
		t.Fatalf("unexpected systemd unit:\n%s", unit)
	}
}
