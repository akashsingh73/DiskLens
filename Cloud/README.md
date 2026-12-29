# DiskLens cloud connector

Go 1.26 or later builds this component. From this folder run `go test ./...` and
`go build -trimpath -o disklens-cloud .`. One test binds the local rclone redirect port
and cancels before following the external redirect. Other tests use fake provider
responses and a mock keyring. No personal accounts are needed.

The desktop build scripts include the helper automatically when Go is on PATH. To build
DiskLens without installing Go, supply a checksum-verified precompiled helper from a
release by setting `DISKLENS_CLOUD_HELPER` to its absolute path (matching the target OS
and architecture). The Mac helper goes in Contents/MacOS and the Qt helper goes beside
the app. Include the third-party notices when distributing.

Each invocation handles one of four operations. Login runs the rclone OAuth flow with
PKCE, requests account selection, identifies the user or drive, and returns only a display
name, provider and stable account key. List verifies identity before streaming a JSON array
of metadata. Delta (`delta <id> [--include-shared]`) uses Google `changes.list` or
Microsoft Graph `/delta` with encrypted change tokens stored inside the connection file
(falling back cleanly to a full listing on first sync or HTTP 410 token expiry), and
optionally enumerates Google Shared Drives. Forget removes a local connection. The GUI passes no OAuth token as an
argument. Keys are generated through the OS random source and kept in the platform keyring.
Credential files use Go's AES-GCM implementation with random nonces and the account key as
associated data. If saving a new connection fails, its newly created key is rolled back;
forgetting removes the encrypted file even if keyring deletion fails and returns a joined
error. Blocked, denied, or expired OAuth clients exit with status `8` (without printing raw
provider payloads) so the desktop UI can point directly at Google desktop client setup.
Google client JSON import ignores authorization and token endpoint URLs.

Use the [Library guide](../Library/README.md) for account setup and limitations.
