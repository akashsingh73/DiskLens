package main

import (
	"bytes"
	"context"
	"errors"
	"github.com/rclone/rclone/lib/oauthutil"
	"github.com/zalando/go-keyring"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

// Run the actual provider setup through the local redirect. Capture the
// first redirect without visiting the provider, then cancel without tokens.
func TestProviderConsent(t *testing.T) {
	old := oauthutil.OpenURL
	defer func() { oauthutil.OpenURL = old }()
	for _, provider := range []string{"drive", "onedrive", "drive"} {
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		called := false
		oauthutil.OpenURL = func(local string) error {
			defer cancel()
			called = true
			c := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
			if !strings.HasPrefix(local, "http://127.0.0.1:") {
				t.Fatal("not loopback")
			}
			res, err := c.Get(local)
			if err != nil {
				t.Fatal("callback unavailable")
			}
			res.Body.Close()
			dst, err := res.Location()
			if err != nil {
				t.Fatal("no redirect")
			}
			q := dst.Query()
			if dst.Scheme != "https" || !strings.Contains(q.Get("prompt"), "select_account") || q.Get("code_challenge_method") != "S256" || q.Get("state") == "" {
				t.Fatal("missing account chooser, PKCE or state")
			}
			if provider == "drive" {
				if dst.Host != "accounts.google.com" || q.Get("scope") != "https://www.googleapis.com/auth/drive.metadata.readonly" {
					t.Fatal("unexpected Google permissions")
				}
			} else if dst.Host != "login.microsoftonline.com" || q.Get("scope") != "Files.Read offline_access" {
				t.Fatal("unexpected Microsoft permissions")
			}
			return nil
		}
		c := connection{Provider: provider}
		err := authorize(ctx, &c)
		cancel()
		if !called {
			t.Fatalf("provider %s did not start local sign-in: %v", provider, err)
		}
		if err == nil || c.Token != "" {
			t.Fatal("cancelled login stored credentials")
		}
	}
}

type pages []string

func (p *pages) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.Method != "GET" || len(*p) == 0 {
		return nil, errors.New("unexpected request")
	}
	data := (*p)[0]
	*p = (*p)[1:]
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(data))}, nil
}
func TestInventory(t *testing.T) {
	for _, tc := range []struct {
		provider  string
		responses pages
	}{
		{"drive", pages{
			`{"user":{"permissionId":"test","emailAddress":"person@example.test"}}`,
			`{"files":[{"id":"f","name":"A","mimeType":"application/vnd.google-apps.folder"}],"nextPageToken":"next"}`,
			`{"files":[{"id":"b","name":"A","size":"8123456789","mimeType":"image/tiff"}]}`,
			`{"files":[{"id":"c","name":"file","size":"10","mimeType":"text/plain"}]}`}},
		{"onedrive", pages{
			`{"id":"test","owner":{"user":{"email":"person@example.test"}}}`,
			`{"value":[{"id":"f","name":"A","folder":{}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/drive/root/children?skip=1"}`,
			`{"value":[{"id":"b","name":"A","size":8123456789}]}`,
			`{"value":[{"id":"c","name":"file","size":10}]}`}},
	} {
		ctx := context.Background()
		client := &http.Client{Transport: &tc.responses}
		a, err := identify(ctx, client, tc.provider)
		if err != nil || a.Name != "person@example.test" || !validID.MatchString(a.ID) {
			t.Fatal("identity mismatch")
		}
		var rows []item
		err = inventory(ctx, client, tc.provider, func() error { return nil }, func(i item) error { rows = append(rows, i); return nil })
		if err != nil || len(rows) != 3 || rows[2].Path != "A/file" || rows[1].Size != 8123456789 || rows[1].Path == rows[0].Path {
			t.Fatalf("incorrect listing %+v %v", rows, err)
		}
	}
}
func TestIncomplete(t *testing.T) {
	for _, raw := range []string{`{}`, `{"files":[],"incompleteSearch":true}`, `{"files":[],"nextPageToken":"a"}`} {
		p := pages{raw, raw}
		if inventory(context.Background(), &http.Client{Transport: &p}, "drive", func() error { return nil }, nil) == nil {
			t.Fatal("partial listing accepted")
		}
	}
	if get(context.Background(), nil, "https://example.test/malicious", nil) == nil {
		t.Fatal("untrusted continuation accepted")
	}
}
func TestIsolatedConnections(t *testing.T) {
	keyring.MockInit()
	s := vault{t.TempDir()}
	a, _ := newAccount("drive", "1", "A")
	same, _ := newAccount("drive", "1", "renamed")
	b, _ := newAccount("drive", "2", "A")
	if a.ID != same.ID || a.ID == b.ID {
		t.Fatal("account collision")
	}
	for _, key := range []string{a.ID, b.ID} {
		if s.save(key, connection{Provider: "drive", Token: "private-sample"}) != nil {
			t.Fatal("save failed")
		}
		data, err := os.ReadFile(s.path(key))
		if err != nil || bytes.Contains(data, []byte("private-sample")) {
			t.Fatal("unprotected data")
		}
	}
	if s.forget(a.ID) != nil {
		t.Fatal("forget failed")
	}
	var c connection
	if s.load(a.ID, &c) == nil || s.load(b.ID, &c) != nil || c.Token != "private-sample" {
		t.Fatal("wrong account removed")
	}
}

func TestResumeAndDesktopClient(t *testing.T) {
	path := t.TempDir() + "/client.json"
	for _, data := range []string{`{"web":{"client_id":"wrong"}}`, `{"installed":{"client_id":"invalid","client_secret":"fake"}}`} {
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := readDesktopClient(path); err == nil {
			t.Fatal("bad credentials type accepted")
		}
	}
	if err := os.WriteFile(path, []byte(`{"installed":{"client_id":"test.apps.googleusercontent.com","client_secret":"example","token_uri":"https://example.test/untrusted"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	app, err := readDesktopClient(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range []connection{{Provider: "drive"}, {Provider: "drive", App: app}, {Provider: "onedrive"}} {
		entry.Token = `{"token_type":"Bearer","access_token":"mock","refresh_token":"mock","expiry":"2100-01-01T00:00:00Z"}`
		client, cfg, err := session(context.Background(), entry)
		if err != nil || client == nil || cfg["token"] == "" {
			t.Fatal("unable to restore session", entry.Provider)
		}
		if entry.App.ID != "" && (cfg["client_id"] != app.ID || cfg["token_url"] != "") {
			t.Fatal("incorrect desktop client import")
		}
	}
}

func TestVaultRollbackAndForgetJoin(t *testing.T) {
	keyring.MockInit()
	origGet, origSet, origDel := keyringGet, keyringSet, keyringDelete
	defer func() {
		keyringGet, keyringSet, keyringDelete = origGet, origSet, origDel
	}()

	a, _ := newAccount("drive", "rollback", "Rollback")
	setCalls, delCalls := 0, 0
	keyringSet = func(svc, id, val string) error {
		setCalls++
		return origSet(svc, id, val)
	}
	keyringDelete = func(svc, id string) error {
		delCalls++
		return origDel(svc, id)
	}
	readOnly := t.TempDir()
	if err := os.Chmod(readOnly, 0500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(readOnly, 0700)
	bad := vault{readOnly}
	if err := bad.save(a.ID, connection{Provider: "drive", Token: "secret"}); err != nil {
		if setCalls != 1 || delCalls != 1 {
			t.Fatalf("expected keyring create+rollback on failed save, got set=%d del=%d", setCalls, delCalls)
		}
		if _, err := keyring.Get(service, a.ID); !errors.Is(err, keyring.ErrNotFound) {
			t.Fatalf("orphan keyring entry kept after failed save: %v", err)
		}
	} else {
		t.Log("directory remained writable; skipping rollback permission check")
	}
	// Fresh account for the forget test so state is independent of the rollback subcheck.
	a2, _ := newAccount("drive", "forget-join", "ForgetJoin")
	keyringSet, keyringDelete = origSet, origDel
	good := vault{t.TempDir()}
	if err := good.save(a2.ID, connection{Provider: "drive", Token: "secret"}); err != nil {
		t.Fatal(err)
	}
	delErr := errors.New("keyring locked")
	keyringDelete = func(svc, id string) error { return delErr }
	err := good.forget(a2.ID)
	if !errors.Is(err, delErr) {
		t.Fatalf("expected keyring error to be returned, got %v", err)
	}
	if _, statErr := os.Stat(good.path(a2.ID)); !os.IsNotExist(statErr) {
		t.Fatalf("expected credential blob to be removed even when keyring delete failed, stat=%v", statErr)
	}
}

func TestClassifyAuthError(t *testing.T) {
	for _, msg := range []string{"Error 401: deleted_client", "invalid_client", "access_denied", "org_internal", "unauthorized_client"} {
		if got := classifyAuthError(errors.New(msg)); got != 8 {
			t.Fatalf("expected exit 8 for %q, got %d", msg, got)
		}
	}
	if got := classifyAuthError(errors.New("context canceled")); got != 2 {
		t.Fatalf("expected exit 2 for generic cancel, got %d", got)
	}
	if got := classifyAuthError(nil); got != 0 {
		t.Fatalf("expected exit 0 for nil, got %d", got)
	}
}

func TestGoogleSharedDrivesAndDelta(t *testing.T) {
	ctx := context.Background()
	sharedPages := pages{
		`{"drives":[{"id":"sd1","name":"Team/Archive"}]}`,
		`{"files":[{"id":"f1","name":"report.pdf","size":"42","mimeType":"application/pdf"}]}`,
		`{"files":[]}`,
	}
	client := &http.Client{Transport: &sharedPages}
	var rows []item
	err := inventoryWithOptions(ctx, client, "drive", true, func() error { return nil }, func(i item) error {
		rows = append(rows, i)
		return nil
	})
	if err != nil || len(rows) != 1 || rows[0].Path != "Shared Drives/Team／Archive/report.pdf" {
		t.Fatalf("shared drive traversal mismatch: rows=%+v err=%v", rows, err)
	}

	// Simulate an expired Google delta token returning 410 Gone, falling back to full listing.
	var calls int
	rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		calls++
		switch calls {
		case 1:
			return &http.Response{StatusCode: http.StatusGone, Body: io.NopCloser(strings.NewReader(`{}`))}, nil
		case 2:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"startPageToken":"tok2"}`))}, nil
		case 3:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"files":[{"id":"x","name":"a.txt","size":"5","mimeType":"text/plain"}]}`))}, nil
		default:
			return nil, errors.New("unexpected call")
		}
	})
	batch, next, err := fetchDelta(ctx, &http.Client{Transport: rt}, "drive", "expired-tok", false, func() error { return nil })
	if err != nil || batch.Mode != "full" || next != "tok2" || len(batch.Items) != 1 {
		t.Fatalf("expected full reset on 410, got batch=%+v next=%q err=%v", batch, next, err)
	}

	// Verify Google delta parent-ID path resolution (both in-batch folders and remote parent lookup).
	drt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/drive/v3/drives"):
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"drives":[{"id":"sd1","name":"Lab"}]}`))}, nil
		case strings.HasPrefix(r.URL.Path, "/drive/v3/changes"):
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{
				"newStartPageToken":"tok3",
				"changes":[
					{"fileId":"dirB","file":{"id":"dirB","name":"2026","mimeType":"application/vnd.google-apps.folder","parents":["dirA"],"driveId":"sd1"}},
					{"fileId":"file1","file":{"id":"file1","name":"img.raw","size":"123","mimeType":"image/raw","parents":["dirB"],"driveId":"sd1"}},
					{"fileId":"gone1","removed":true}
				]
			}`))}, nil
		case r.URL.Path == "/drive/v3/files/dirA":
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"id":"dirA","name":"Shots","parents":["sd1"],"driveId":"sd1"}`))}, nil
		default:
			return nil, errors.New("unexpected URL: " + r.URL.String())
		}
	})
	dBatch, dNext, err := fetchDelta(ctx, &http.Client{Transport: drt}, "drive", "tok2", true, func() error { return nil })
	if err != nil || dBatch.Mode != "delta" || dNext != "tok3" {
		t.Fatalf("delta path resolution failed: batch=%+v next=%q err=%v", dBatch, dNext, err)
	}
	if len(dBatch.Items) != 2 || dBatch.Items[1].Path != "Shared Drives/Lab/Shots/2026/img.raw" {
		t.Fatalf("expected resolved shared-drive path, got %+v", dBatch.Items)
	}
	if len(dBatch.Deleted) != 1 || dBatch.Deleted[0] != "gone1" {
		t.Fatalf("expected deleted ID gone1, got %+v", dBatch.Deleted)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
