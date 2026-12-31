# DiskLens Peer (`disklens-peer`)

Pure-Go, zero-dependency peer helper for **tailnet / LAN snapshot sync** and **live read-only remote Scanner** across macOS, Windows, and Linux.

- **Security:** Mutual TLS 1.3 with pinned ECDSA P-256 SHA-256 fingerprints. Pairing uses a single-use 5-minute code (`XXXX-XXXX`) verified in constant time with attempt limiting. Off by default.
- **Strictly read-only:** Only explicitly allowlisted folders can be scanned. Symlinks and mount boundaries are never followed, `..` / symlink escapes are rejected, and there are zero delete/trash/write endpoints.
- **Tailscale-ready:** Discovers peers via `tailscale status --json` (read-only), and also works over plain LAN IPs, WireGuard, or SSH tunnels.

## Build & test

```sh
cd Peer
go test -v -race ./...
go vet ./...
CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o disklens-peer .
```

The macOS `build.sh` script compiles and bundles `disklens-peer` automatically via `Peer/package-mac.sh` when Go is installed (or via `DISKLENS_PEER_HELPER`). `Portable/Desktop/CMakeLists.txt` does the same for Windows and Linux builds.

## Headless server / NAS usage

Run `disklens-peer` directly on any Linux/Windows/macOS box with no GUI required:

```sh
# 1. Share a folder read-only and print a one-time pairing code
./disklens-peer share-add "Archive" /mnt/archive
./disklens-peer pair-code

# 2. Serve over Tailscale / LAN (default :47821)
./disklens-peer serve --listen :47821 --snapshot-dir /mnt/archive-snapshots
```

On another computer, open **DiskLens → Library → Peers**, click **Pair…** next to the Tailscale host (or **Pair Manually…**), enter the code, and click **Check Shares → Scan Live** or **Pull Snapshots**.

## CLI commands

| Command | Purpose |
| --- | --- |
| `init` | Create/print local peer identity fingerprint |
| `tailscale` | List Tailscale peers from `tailscale status --json` |
| `share-add <name> <path>` / `share-remove <id>` / `share-list` | Manage read-only allowlisted shares |
| `pair-code` | Create a single-use 5-minute pairing code |
| `pair <addr> <code> [--name label]` | Pair over TLS and pin the server fingerprint |
| `trust <name> <fingerprint> <addr>` | Pin a peer explicitly for headless automation |
| `peers` / `unpair <id>` | List or revoke paired peers |
| `serve --listen :47821 [--share Name=/path] [--snapshot-dir dir]` | Run read-only mTLS peer server |
| `sources <peer>` | List shared folders and snapshots on a paired peer |
| `pull <peer> <out-dir> [--include-live]` | Download gzipped `.disklens` snapshots (or synthesize from live shares) |
| `scan <peer> <share-id> [--top N]` | Stream live NDJSON scan progress, folders, and tree result |
| `service-template [--format launchd\|systemd]` | Print a user-level launchd or systemd unit |
| `install-service` / `uninstall-service` | Write or remove the user-level LaunchAgent / systemd unit |

### Running as a headless background service

```sh
# macOS LaunchAgent or Linux systemd user unit (no root required):
./disklens-peer install-service --snapshot-dir /mnt/archive-snapshots
```

The command writes the unit file and prints the exact `launchctl` or `systemctl --user` line to enable it. On Windows, register `disklens-peer.exe serve --listen :47821` via Task Scheduler.
