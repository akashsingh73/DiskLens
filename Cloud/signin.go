// DiskLens Cloud runs one request per process. The rclone provider backends
// handle consent and refresh. We never load the user's rclone configuration.
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strings"
	"time"

	_ "github.com/rclone/rclone/backend/drive"
	_ "github.com/rclone/rclone/backend/onedrive"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/lib/oauthutil"
	"golang.org/x/oauth2"
)

type account struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Provider string `json:"provider"`
}

type googleApp struct {
	ID     string `json:"client_id"`
	Secret string `json:"client_secret"`
}

type connection struct {
	Provider     string
	App          googleApp
	Token        string
	DeltaToken   string `json:"delta_token,omitempty"`
	SharedDrives bool   `json:"shared_drives,omitempty"`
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

// A desktop client file supplies only the client pair. Authorization endpoints,
// scopes, redirect address and browser are controlled by the rclone backend.
func readDesktopClient(path string) (googleApp, error) {
	var client struct {
		Installed googleApp `json:"installed"`
	}
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 65536 {
		return googleApp{}, errors.New("invalid client file")
	}
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &client) != nil ||
		!strings.HasSuffix(client.Installed.ID, ".apps.googleusercontent.com") || client.Installed.Secret == "" {
		return googleApp{}, errors.New("expected a Google desktop client")
	}
	return client.Installed, nil
}

func backend(c connection) (*fs.RegInfo, configmap.Simple, error) {
	cfg := configmap.Simple{}
	switch c.Provider {
	case "drive":
		cfg["scope"] = "drive.metadata.readonly"
		if c.App.ID != "" {
			cfg["client_id"] = c.App.ID
			cfg["client_secret"] = c.App.Secret
		}
	case "onedrive":
		cfg["region"] = "global"
		cfg["access_scopes"] = "Files.Read offline_access"
	default:
		return nil, nil, errors.New("unknown service")
	}
	if c.Token != "" {
		cfg["token"] = c.Token
	}
	ri, err := fs.Find(c.Provider)
	if err != nil {
		return nil, nil, err
	}
	// Customize this invocation, leaving the process-wide registry intact.
	copyRI := *ri
	copyRI.Config = func(ctx context.Context, name string, m configmap.Mapper, in fs.ConfigIn) (*fs.ConfigOut, error) {
		out, err := ri.Config(ctx, name, m, in)
		if err == nil && out != nil {
			if opts, ok := out.OAuth.(*oauthutil.Options); ok {
				local := *opts.OAuth2Config
				local.UsePKCE = true
				opts.OAuth2Config = &local
				prompt := "select_account"
				if c.Provider == "drive" {
					prompt = "select_account consent"
				}
				opts.OAuth2Opts = append(opts.OAuth2Opts, oauth2.SetAuthURLParam("prompt", prompt))
			}
		}
		return out, err
	}
	return &copyRI, cfg, nil
}

func classifyAuthError(err error) int {
	if err == nil {
		return 0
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

func authorize(ctx context.Context, c *connection) error {
	ri, cfg, err := backend(*c)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	answers := configmap.Simple{"config_is_local": "true", "config_shared_client_id": "true"}
	result, err := fs.BackendConfig(fs.ConfigOAuthOnly(ctx), "disklens", cfg, ri, answers, fs.ConfigIn{})
	if err != nil {
		return err
	}
	if (result != nil && (result.Error != "" || result.Option != nil)) || cfg["token"] == "" {
		return errors.New("incomplete authorization")
	}
	var token oauth2.Token
	if json.Unmarshal([]byte(cfg["token"]), &token) != nil || token.AccessToken == "" || token.RefreshToken == "" {
		return errors.New("provider did not grant offline access")
	}
	c.Token = cfg["token"]
	return nil
}

// Reuse the same backend profile for refresh and for read-only inventory.
// The credential mapper may be updated when the token is renewed.
func session(ctx context.Context, c connection) (*http.Client, configmap.Simple, error) {
	ri, cfg, err := backend(c)
	if err != nil {
		return nil, nil, err
	}
	step := fs.ConfigIn{}
	for range 8 {
		out, err := ri.Config(ctx, "disklens", cfg, step)
		if err != nil {
			return nil, nil, err
		}
		if out == nil {
			break
		}
		if opt, ok := out.OAuth.(*oauthutil.Options); ok {
			client, _, err := oauthutil.NewClient(ctx, "disklens", cfg, opt.OAuth2Config)
			if err != nil {
				return nil, nil, err
			}
			client.Timeout = time.Minute
			client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
			return client, cfg, nil
		}
		step = fs.ConfigIn{State: out.State, Result: out.Result}
		if out.Option != nil {
			if out.Option.Name != "config_shared_client_id" {
				break
			}
			step.Result = "true"
		}
	}
	return nil, nil, errors.New("missing OAuth configuration")
}
