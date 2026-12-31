// DiskLens Cloud runs one request per process with zero embedded rclone.
// OAuth 2.0 + PKCE (S256) and token refresh use golang.org/x/oauth2 directly.
package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"time"

	"golang.org/x/oauth2"
)

type account struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Provider string `json:"provider"`
}

type oauthApp struct {
	ID     string `json:"client_id"`
	Secret string `json:"client_secret,omitempty"`
	Tenant string `json:"tenant,omitempty"`
}

type connection struct {
	Provider     string
	App          oauthApp
	S3           *s3Config `json:"s3,omitempty"`
	Token        string
	DeltaToken   string `json:"delta_token,omitempty"`
	SharedDrives bool   `json:"shared_drives,omitempty"`
}

var errMissingClient = errors.New("missing oauth client")

// Overridable in tests so loopback OAuth flows can be exercised without opening a browser.
var openBrowser = launchBrowser

func launchBrowser(rawURL string) error {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", rawURL)
	case "windows":
		cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", rawURL)
	default:
		cmd = exec.Command("xdg-open", rawURL)
	}
	return cmd.Start()
}

func clientVaultKey(provider string) string {
	switch provider {
	case "drive":
		return desktopKey // "google-desktop" (keeps compatibility with existing saved clients)
	case "onedrive":
		return "onedrive-desktop"
	case "dropbox":
		return "dropbox-desktop"
	default:
		return ""
	}
}

func isOAuthProvider(provider string) bool {
	return provider == "drive" || provider == "onedrive" || provider == "dropbox"
}

func newAccount(provider, id, name string) (account, error) {
	if id == "" {
		return account{}, errors.New("missing account identity")
	}
	hash := sha256.Sum256([]byte(provider + "\x00" + id))
	key := hex.EncodeToString(hash[:])
	name = strings.Join(strings.Fields(name), " ")
	if name == "" {
		name = "Account " + key[:8]
	}
	return account{key, name, provider}, nil
}

func validateOAuthApp(provider string, app oauthApp) (oauthApp, error) {
	app.ID = strings.TrimSpace(app.ID)
	app.Secret = strings.TrimSpace(app.Secret)
	app.Tenant = strings.TrimSpace(app.Tenant)
	switch provider {
	case "drive":
		if !strings.HasSuffix(app.ID, ".apps.googleusercontent.com") || app.Secret == "" {
			return oauthApp{}, errors.New("expected a Google desktop OAuth client ID and secret")
		}
		app.Tenant = ""
	case "onedrive":
		if len(app.ID) < 8 || strings.ContainsAny(app.ID, " \t\r\n") {
			return oauthApp{}, errors.New("expected a Microsoft Entra application (client) ID")
		}
		if app.Tenant == "" {
			app.Tenant = "common"
		}
		if strings.ContainsAny(app.Tenant, "/\\?#@ \t\r\n") {
			return oauthApp{}, errors.New("invalid Microsoft tenant")
		}
	case "dropbox":
		if len(app.ID) < 6 || strings.ContainsAny(app.ID, " \t\r\n") {
			return oauthApp{}, errors.New("expected a Dropbox app key")
		}
		app.Tenant = ""
	default:
		return oauthApp{}, errors.New("unknown provider")
	}
	return app, nil
}

// A desktop client file supplies only the client pair. Authorization endpoints,
// scopes, redirect address and browser are always controlled by DiskLens.
func readDesktopClient(path string) (oauthApp, error) {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 65536 {
		return oauthApp{}, errors.New("invalid client file")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return oauthApp{}, errors.New("could not read client file")
	}
	var wrapped struct {
		Installed oauthApp `json:"installed"`
	}
	if json.Unmarshal(data, &wrapped) == nil && wrapped.Installed.ID != "" {
		return validateOAuthApp("drive", wrapped.Installed)
	}
	var plain oauthApp
	if json.Unmarshal(data, &plain) == nil && plain.ID != "" {
		return validateOAuthApp("drive", plain)
	}
	return oauthApp{}, errors.New("expected a Google desktop client")
}

func oauthConfigFor(provider string, app oauthApp, redirectURL string) (*oauth2.Config, []oauth2.AuthCodeOption, error) {
	validated, err := validateOAuthApp(provider, app)
	if err != nil {
		return nil, nil, err
	}
	switch provider {
	case "drive":
		return &oauth2.Config{
				ClientID:     validated.ID,
				ClientSecret: validated.Secret,
				RedirectURL:  redirectURL,
				Scopes:       []string{"https://www.googleapis.com/auth/drive.metadata.readonly"},
				Endpoint: oauth2.Endpoint{
					AuthURL:  "https://accounts.google.com/o/oauth2/v2/auth",
					TokenURL: "https://oauth2.googleapis.com/token",
				},
			}, []oauth2.AuthCodeOption{
				oauth2.SetAuthURLParam("access_type", "offline"),
				oauth2.SetAuthURLParam("prompt", "select_account consent"),
			}, nil
	case "onedrive":
		tenant := validated.Tenant
		if tenant == "" {
			tenant = "common"
		}
		return &oauth2.Config{
				ClientID:     validated.ID,
				ClientSecret: validated.Secret,
				RedirectURL:  redirectURL,
				Scopes:       []string{"Files.Read", "offline_access", "User.Read"},
				Endpoint: oauth2.Endpoint{
					AuthURL:  "https://login.microsoftonline.com/" + url.PathEscape(tenant) + "/oauth2/v2.0/authorize",
					TokenURL: "https://login.microsoftonline.com/" + url.PathEscape(tenant) + "/oauth2/v2.0/token",
				},
			}, []oauth2.AuthCodeOption{
				oauth2.SetAuthURLParam("prompt", "select_account"),
			}, nil
	case "dropbox":
		return &oauth2.Config{
				ClientID:     validated.ID,
				ClientSecret: validated.Secret,
				RedirectURL:  redirectURL,
				Scopes:       []string{"files.metadata.read", "account_info.read"},
				Endpoint: oauth2.Endpoint{
					AuthURL:  "https://www.dropbox.com/oauth2/authorize",
					TokenURL: "https://api.dropboxapi.com/oauth2/token",
				},
			}, []oauth2.AuthCodeOption{
				oauth2.SetAuthURLParam("token_access_type", "offline"),
			}, nil
	default:
		return nil, nil, errors.New("unknown service")
	}
}

func isOAuthAuthError(err error) bool {
	if err == nil {
		return false
	}
	var retrieveErr *oauth2.RetrieveError
	if errors.As(err, &retrieveErr) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "invalid_grant") || strings.Contains(msg, "oauth2: token expired")
}

func classifyAuthError(err error) int {
	if err == nil {
		return 0
	}
	if errors.Is(err, errMissingClient) {
		return 6
	}
	text := strings.ToLower(err.Error())
	for _, code := range []string{
		"deleted_client",
		"invalid_client",
		"access_denied",
		"org_internal",
		"unauthorized_client",
	} {
		if strings.Contains(text, code) {
			return 8
		}
	}
	return 2
}

func randomState() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

func listenLoopback() (net.Listener, string, error) {
	// Prefer 53682 so exact redirect registrations (e.g. Dropbox / Entra) work cleanly.
	ln, err := net.Listen("tcp", "127.0.0.1:53682")
	if err != nil {
		ln, err = net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return nil, "", err
		}
	}
	return ln, fmt.Sprintf("http://127.0.0.1:%d/", ln.Addr().(*net.TCPAddr).Port), nil
}

func authorize(ctx context.Context, c *connection) error {
	if !isOAuthProvider(c.Provider) {
		return errors.New("unknown service")
	}
	if strings.TrimSpace(c.App.ID) == "" {
		return errMissingClient
	}
	ln, redirectURL, err := listenLoopback()
	if err != nil {
		return err
	}
	defer ln.Close()

	cfg, authOpts, err := oauthConfigFor(c.Provider, c.App, redirectURL)
	if err != nil {
		return errMissingClient
	}
	state, err := randomState()
	if err != nil {
		return err
	}
	verifier := oauth2.GenerateVerifier()
	opts := append([]oauth2.AuthCodeOption{}, authOpts...)
	opts = append(opts, oauth2.S256ChallengeOption(verifier))
	authURL := cfg.AuthCodeURL(state, opts...)

	type callbackResult struct {
		code string
		err  error
	}
	ch := make(chan callbackResult, 1)
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if errCode := q.Get("error"); errCode != "" {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			w.WriteHeader(http.StatusBadRequest)
			_, _ = fmt.Fprintf(w, "<!doctype html><meta charset=utf-8><title>DiskLens</title><p>Sign-in did not complete: %s. You can close this tab.</p>", html.EscapeString(errCode))
			select {
			case ch <- callbackResult{err: errors.New(errCode)}:
			default:
			}
			return
		}
		gotState := q.Get("state")
		code := q.Get("code")
		if gotState == "" || code == "" || subtle.ConstantTimeCompare([]byte(gotState), []byte(state)) != 1 {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte("Invalid OAuth state. Please retry from DiskLens."))
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte("<!doctype html><meta charset=utf-8><title>DiskLens</title><body style='font-family:-apple-system,system-ui,sans-serif;padding:48px;text-align:center'><h2>Signed in to DiskLens</h2><p>You can close this browser tab and return to DiskLens.</p></body>"))
		select {
		case ch <- callbackResult{code: code}:
		default:
		}
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	defer srv.Shutdown(context.Background())

	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	if err := openBrowser(authURL); err != nil {
		return err
	}

	var res callbackResult
	select {
	case res = <-ch:
	case <-ctx.Done():
		return ctx.Err()
	}
	if res.err != nil {
		return res.err
	}
	tok, err := cfg.Exchange(ctx, res.code, oauth2.VerifierOption(verifier))
	if err != nil {
		return err
	}
	if tok.AccessToken == "" || tok.RefreshToken == "" {
		return errors.New("provider did not grant offline access")
	}
	raw, err := json.Marshal(tok)
	if err != nil {
		return err
	}
	c.Token = string(raw)
	return nil
}

type trackingTokenSource struct {
	base oauth2.TokenSource
	mu   sync.Mutex
	raw  string
}

func (t *trackingTokenSource) Token() (*oauth2.Token, error) {
	tok, err := t.base.Token()
	if err != nil {
		return nil, err
	}
	if b, merr := json.Marshal(tok); merr == nil {
		t.mu.Lock()
		t.raw = string(b)
		t.mu.Unlock()
	}
	return tok, nil
}

func (t *trackingTokenSource) current() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.raw
}

func session(ctx context.Context, c connection) (*http.Client, func() string, error) {
	if c.Provider == "s3" {
		return &http.Client{
			Timeout:       time.Minute,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}, func() string { return "" }, nil
	}
	cfg, _, err := oauthConfigFor(c.Provider, c.App, "http://127.0.0.1:53682/")
	if err != nil {
		return nil, nil, err
	}
	var tok oauth2.Token
	if err := json.Unmarshal([]byte(c.Token), &tok); err != nil {
		return nil, nil, errors.New("missing OAuth token")
	}
	ts := &trackingTokenSource{
		base: cfg.TokenSource(ctx, &tok),
		raw:  c.Token,
	}
	client := &http.Client{
		Timeout: time.Minute,
		Transport: &oauth2.Transport{
			Base:   http.DefaultTransport,
			Source: ts,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return client, ts.current, nil
}
