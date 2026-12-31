# DiskLens cloud connector

Go 1.26 or later builds this component. From this folder run `go test -v -race ./...` and
`go build -trimpath -o disklens-cloud .`.

**Zero embedded rclone:** `disklens-cloud` uses only `golang.org/x/oauth2` (with PKCE `S256`) and
`github.com/zalando/go-keyring`, keeping the helper small (~7 MB stripped) and showing your own
OAuth app name on consent screens instead of `rclone`. External `rclone` CLI remotes remain
available in the desktop app as an optional fallback for other providers.

## Supported Providers
- **Google Drive** (`drive`): Drive API v3 metadata listing, Shared Drives, and `changes.list`
  incremental delta sync with parent-ID path resolution. Bring your own Google Desktop OAuth client
  (`.json` import or Client ID + Secret). Note: in Google **Testing** mode, refresh tokens expire
  every **7 days** unless published (or **Internal** on Google Workspace).
- **OneDrive** (`onedrive`): Microsoft Graph v1.0 listing and `/delta` sync. Bring your own
  Microsoft Entra Application (client) ID (redirect URI `http://127.0.0.1:53682/`, scopes
  `Files.Read offline_access User.Read`).
- **Dropbox** (`dropbox`): API v2 `list_folder` listing and cursor-based delta sync (redirect URI
  `http://127.0.0.1:53682/`, scopes `files.metadata.read account_info.read`).
- **S3-compatible** (`s3`): Pure-Go AWS Signature Version 4 `ListObjectsV2` for AWS S3,
  Cloudflare R2, Backblaze B2, Wasabi, and MinIO using read-only keys (no OAuth required).

## Subcommands
- `client-status` — returns masked client configuration status per OAuth provider (never secrets).
- `client-set <provider>` — reads `{"client_id","client_secret","tenant"}` JSON from **stdin** and saves it encrypted.
- `client-clear <provider>` — removes a saved custom OAuth client.
- `login <provider> [client-json]` — runs loopback PKCE OAuth (`127.0.0.1:53682`, falling back to `:0`), identifies the account, and returns display metadata + stable account key.
- `login-s3` — reads S3 config JSON from **stdin**, verifies read access with a 1-key `ListObjectsV2` call, and saves it encrypted.
- `list <id> [--include-shared]` — streams a JSON array of metadata.
- `delta <id> [--include-shared]` — incremental sync (`changes.list`, Graph `/delta`, Dropbox cursor, or full listing for S3).
- `forget <id>` — removes the encrypted credential file and keyring key.

## Security
- No secrets or OAuth tokens are passed on command-line arguments or printed to stdout.
- Each credential and custom OAuth client is encrypted with AES-256-GCM using a random OS-keyring key.
- Google client JSON import ignores authorization and token endpoint URLs.
- Blocked, denied, or expired OAuth clients exit with status `8`; missing/invalid client config exits `6`.

Use the [Library guide](../Library/README.md) for account setup and limitations.
