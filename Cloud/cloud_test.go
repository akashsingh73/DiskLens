package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"github.com/zalando/go-keyring"
	"golang.org/x/oauth2"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

// Run the pure-Go OAuth 2.0 + PKCE flow through the local loopback listener.
// Capture the authorization URL without following the external redirect.
func TestProviderConsent(t *testing.T) {
	old := openBrowser
	defer func() { openBrowser = old }()
	cases := []struct {
		provider string
		app      oauthApp
		host     string
		scope    string
	}{
		{"drive", oauthApp{ID: "test.apps.googleusercontent.com", Secret: "sec"}, "accounts.google.com", "https://www.googleapis.com/auth/drive.metadata.readonly"},
		{"onedrive", oauthApp{ID: "12345678-1234-1234-1234-1234567890ab"}, "login.microsoftonline.com", "Files.Read offline_access User.Read"},
		{"dropbox", oauthApp{ID: "dbxappkey123"}, "www.dropbox.com", "files.metadata.read account_info.read"},
	}
	for _, tc := range cases {
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		called := false
		openBrowser = func(authURL string) error {
			defer cancel()
			called = true
			dst, err := url.Parse(authURL)
			if err != nil {
				t.Fatalf("invalid auth URL %q: %v", authURL, err)
			}
			q := dst.Query()
			if dst.Scheme != "https" || dst.Host != tc.host || q.Get("code_challenge_method") != "S256" || q.Get("state") == "" {
				t.Fatalf("unexpected OAuth URL for %s: %s", tc.provider, authURL)
			}
			if !strings.HasPrefix(q.Get("redirect_uri"), "http://127.0.0.1:") {
				t.Fatalf("redirect not loopback: %s", q.Get("redirect_uri"))
			}
			if q.Get("scope") != tc.scope {
				t.Fatalf("unexpected scope for %s: got %q want %q", tc.provider, q.Get("scope"), tc.scope)
			}
			if tc.provider == "drive" && !strings.Contains(q.Get("prompt"), "select_account") {
				t.Fatal("Google prompt missing select_account")
			}
			if tc.provider == "dropbox" && q.Get("token_access_type") != "offline" {
				t.Fatal("Dropbox missing offline token_access_type")
			}
			return nil
		}
		c := connection{Provider: tc.provider, App: tc.app}
		err := authorize(ctx, &c)
		cancel()
		if !called {
			t.Fatalf("provider %s did not launch browser: %v", tc.provider, err)
		}
		if err == nil || c.Token != "" {
			t.Fatal("cancelled login stored credentials")
		}
	}

	// Missing custom client must exit 6 (never call a shared rclone client).
	c := connection{Provider: "drive"}
	if err := authorize(context.Background(), &c); !errors.Is(err, errMissingClient) || classifyAuthError(err) != 6 {
		t.Fatalf("expected errMissingClient (exit 6), got %v", err)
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
	for _, entry := range []connection{
		{Provider: "drive", App: app},
		{Provider: "onedrive", App: oauthApp{ID: "12345678-1234-1234-1234-1234567890ab"}},
		{Provider: "dropbox", App: oauthApp{ID: "dbxappkey123"}},
	} {
		entry.Token = `{"token_type":"Bearer","access_token":"mock","refresh_token":"mock","expiry":"2100-01-01T00:00:00Z"}`
		client, tokenNow, err := session(context.Background(), entry)
		if err != nil || client == nil || tokenNow() == "" {
			t.Fatal("unable to restore session", entry.Provider, err)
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

func TestClientConfigCommands(t *testing.T) {
	keyring.MockInit()
	store := vault{t.TempDir()}

	var out bytes.Buffer
	if code := runWithStdin(context.Background(), []string{"client-set", "drive"},
		strings.NewReader(`{"client_id":"1234567890.apps.googleusercontent.com","client_secret":"super-secret-value"}`),
		&out, store); code != 0 {
		t.Fatalf("client-set drive failed with code %d", code)
	}
	if strings.Contains(out.String(), "super-secret-value") {
		t.Fatal("client-set leaked secret to stdout")
	}

	out.Reset()
	if code := runWithStdin(context.Background(), []string{"client-status"}, nil, &out, store); code != 0 {
		t.Fatalf("client-status failed with code %d", code)
	}
	if !strings.Contains(out.String(), `"configured":true`) || strings.Contains(out.String(), "super-secret-value") {
		t.Fatalf("unexpected client-status output: %s", out.String())
	}

	if code := runWithStdin(context.Background(), []string{"client-clear", "drive"}, nil, &out, store); code != 0 {
		t.Fatalf("client-clear failed with code %d", code)
	}
	out.Reset()
	_ = runWithStdin(context.Background(), []string{"client-status"}, nil, &out, store)
	if !strings.Contains(out.String(), `"drive":{"configured":false}`) {
		t.Fatalf("expected drive cleared, got %s", out.String())
	}
}

func TestDropboxDeltaAndReset(t *testing.T) {
	ctx := context.Background()
	var step int
	rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		step++
		switch step {
		case 1:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"account_id":"dbid:1","email":"db@example.test"}`))}, nil
		case 2:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{
				"entries":[
					{".tag":"folder","id":"id:f1","name":"Docs","path_display":"/Docs"},
					{".tag":"file","id":"id:1","name":"a.pdf","path_display":"/Docs/a.pdf","size":42,"server_modified":"2026-01-01T00:00:00Z"}
				],
				"cursor":"cur1","has_more":false
			}`))}, nil
		case 3:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{
				"entries":[
					{".tag":"deleted","id":"id:1","name":"a.pdf","path_display":"/Docs/a.pdf"},
					{".tag":"file","id":"id:2","name":"b.txt","path_display":"/b.txt","size":7}
				],
				"cursor":"cur2","has_more":false
			}`))}, nil
		case 4:
			return &http.Response{StatusCode: http.StatusConflict, Body: io.NopCloser(strings.NewReader(`{"error_summary":"reset"}`))}, nil
		case 5:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"entries":[],"cursor":"cur3","has_more":false}`))}, nil
		default:
			return nil, errors.New("unexpected Dropbox call")
		}
	})
	client := &http.Client{Transport: rt}
	acc, err := dropboxIdentify(ctx, client)
	if err != nil || acc.Provider != "dropbox" || acc.Name != "db@example.test" {
		t.Fatalf("dropboxIdentify failed: %+v %v", acc, err)
	}
	b1, cur1, err := dropboxDelta(ctx, client, "", func() error { return nil })
	if err != nil || b1.Mode != "full" || cur1 != "cur1" || len(b1.Items) != 2 || b1.Items[1].Path != "Docs/a.pdf" {
		t.Fatalf("dropbox full delta failed: %+v cur=%q err=%v", b1, cur1, err)
	}
	b2, cur2, err := dropboxDelta(ctx, client, cur1, func() error { return nil })
	if err != nil || b2.Mode != "delta" || cur2 != "cur2" || len(b2.Deleted) != 1 || b2.Items[0].Path != "b.txt" {
		t.Fatalf("dropbox incremental delta failed: %+v cur=%q err=%v", b2, cur2, err)
	}
	b3, cur3, err := dropboxDelta(ctx, client, cur2, func() error { return nil })
	if err != nil || b3.Mode != "full" || cur3 != "cur3" {
		t.Fatalf("dropbox 409 reset failed: %+v cur=%q err=%v", b3, cur3, err)
	}
}

func TestS3SigV4AndListObjectsV2(t *testing.T) {
	keyring.MockInit()
	var sawSigV4 bool
	var calls int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		auth := r.Header.Get("Authorization")
		if strings.HasPrefix(auth, "AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/") && r.Header.Get("X-Amz-Content-Sha256") != "" {
			sawSigV4 = true
		}
		w.Header().Set("Content-Type", "application/xml")
		if r.URL.Query().Get("continuation-token") == "" {
			_, _ = io.WriteString(w, `<ListBucketResult>
				<IsTruncated>true</IsTruncated>
				<NextContinuationToken>p2</NextContinuationToken>
				<Contents><Key>photos/</Key><Size>0</Size></Contents>
				<Contents><Key>photos/a.jpg</Key><Size>1024</Size><LastModified>2026-02-01T12:00:00Z</LastModified></Contents>
			</ListBucketResult>`)
		} else {
			_, _ = io.WriteString(w, `<ListBucketResult>
				<IsTruncated>false</IsTruncated>
				<Contents><Key>photos/b.raw</Key><Size>4096</Size><LastModified>2026-02-02T12:00:00Z</LastModified></Contents>
			</ListBucketResult>`)
		}
	}))
	defer srv.Close()

	store := vault{t.TempDir()}
	var out bytes.Buffer
	payload := `{"endpoint":"` + srv.URL + `","region":"us-east-1","bucket":"archive","prefix":"photos/","access_key":"AKIAEXAMPLE","secret_key":"SECRETEXAMPLE","path_style":true}`
	if code := runWithStdin(context.Background(), []string{"login-s3"}, strings.NewReader(payload), &out, store); code != 0 {
		t.Fatalf("login-s3 failed with code %d", code)
	}
	if !sawSigV4 {
		t.Fatal("missing AWS4-HMAC-SHA256 signature header")
	}
	if strings.Contains(out.String(), "SECRETEXAMPLE") {
		t.Fatal("login-s3 leaked secret key")
	}
	// Extract account id from login-s3 JSON response and list all pages.
	var acc account
	if err := json.Unmarshal(out.Bytes(), &acc); err != nil {
		t.Fatalf("invalid login-s3 JSON %q: %v", out.String(), err)
	}
	out.Reset()
	if code := runWithStdin(context.Background(), []string{"list", acc.ID}, nil, &out, store); code != 0 {
		t.Fatalf("list s3 failed with code %d", code)
	}
	if !strings.Contains(out.String(), `"Path":"a.jpg"`) || !strings.Contains(out.String(), `"Path":"b.raw"`) {
		t.Fatalf("unexpected S3 listing output: %s", out.String())
	}
	if calls < 2 {
		t.Fatalf("expected multi-page S3 listing, got %d calls", calls)
	}

	// Verify virtual folder emission & partial-prefix safety.
	if got := stripS3Prefix("photos/a.jpg", "photo"); got != "photos/a.jpg" {
		t.Fatalf("partial prefix stripped wrongly: %q", got)
	}
	if got := stripS3Prefix("photos/a.jpg", "photos"); got != "a.jpg" {
		t.Fatalf("segment prefix not stripped: %q", got)
	}
	var emitted []item
	_ = s3List(context.Background(), &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>2026/raw/img.dng</Key><Size>12</Size></Contents></ListBucketResult>`))}, nil
	})}, s3Config{Endpoint: "https://s3.us-east-1.amazonaws.com", Region: "us-east-1", Bucket: "b", AccessKey: "k", SecretKey: "s"}, 0, func(it item) error {
		emitted = append(emitted, it)
		return nil
	})
	if len(emitted) != 3 || !emitted[0].IsDir || emitted[0].Path != "2026" || !emitted[1].IsDir || emitted[1].Path != "2026/raw" || emitted[2].IsDir {
		t.Fatalf("expected 2 virtual dirs + 1 file, got %+v", emitted)
	}

	// Expired refresh token must map to errAuth (exit 4), not generic network error.
	if !isOAuthAuthError(&oauth2.RetrieveError{ErrorCode: "invalid_grant"}) {
		t.Fatal("RetrieveError should classify as auth error")
	}

	// reset-delta clears stored cursor without wiping the connection.
	var stored connection
	if err := store.load(acc.ID, &stored); err != nil {
		t.Fatal(err)
	}
	stored.DeltaToken = "cur-123"
	if err := store.save(acc.ID, stored); err != nil {
		t.Fatal(err)
	}
	if code := runWithStdin(context.Background(), []string{"reset-delta", acc.ID}, nil, &out, store); code != 0 {
		t.Fatalf("reset-delta failed with code %d", code)
	}
	var after connection
	if err := store.load(acc.ID, &after); err != nil || after.DeltaToken != "" {
		t.Fatalf("expected DeltaToken cleared, got %q err=%v", after.DeltaToken, err)
	}

	// Non-reset Dropbox 409 must return errIncomplete (not trigger full wipe/reset).
	_, derr := dropboxPost(context.Background(), &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusConflict, Body: io.NopCloser(strings.NewReader(`{"error_summary":"path/not_found/"}`))}, nil
	})}, dropboxAPI+"/files/list_folder/continue", map[string]any{"cursor": "c"}, nil)
	if !errors.Is(derr, errIncomplete) {
		t.Fatalf("expected errIncomplete for non-reset 409, got %v", derr)
	}

	// Streaming NDJSON delta mode (--stream) emits meta, item, and end lines in order.
	out.Reset()
	if code := runWithStdin(context.Background(), []string{"delta", acc.ID, "--stream"}, nil, &out, store); code != 0 {
		t.Fatalf("delta --stream failed with code %d", code)
	}
	streamLines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(streamLines) < 3 || !strings.Contains(streamLines[0], `"type":"meta"`) || !strings.Contains(streamLines[len(streamLines)-1], `"type":"end"`) {
		t.Fatalf("unexpected delta --stream output: %s", out.String())
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
