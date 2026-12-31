package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func extractFlag(args []string, name string) (string, []string) {
	for i := 0; i < len(args); i++ {
		if args[i] == name && i+1 < len(args) {
			val := args[i+1]
			rest := append(append([]string{}, args[:i]...), args[i+2:]...)
			return val, rest
		}
	}
	return "", args
}

func main() {
	args := os.Args[1:]
	dataDir, args := extractFlag(args, "--data-dir")
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: disklens-peer <init|tailscale|serve|pair-code|pair|trust|peers|unpair|share-add|share-remove|share-list|sources|pull|scan> [...]")
		os.Exit(2)
	}
	store, err := openPeerStore(dataDir)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	outJSON := func(v any) {
		if err := json.NewEncoder(os.Stdout).Encode(v); err != nil {
			os.Exit(1)
		}
	}

	switch args[0] {
	case "init":
		id, err := store.ensureIdentity()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]string{
			"fingerprint": id.Fingerprint,
			"name":        id.Name,
			"data_dir":    store.dir,
		})
	case "tailscale":
		outJSON(discoverTailscale(ctx))
	case "share-add":
		if len(args) < 3 {
			fmt.Fprintln(os.Stderr, "usage: disklens-peer share-add <name> <path>")
			os.Exit(2)
		}
		sh, err := store.addShare(args[1], args[2])
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(sh)
	case "share-remove":
		if len(args) < 2 {
			os.Exit(2)
		}
		if err := store.removeShare(args[1]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]bool{"ok": true})
	case "share-list":
		shares, err := store.loadShares()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(shares)
	case "pair-code":
		code, expires, err := store.createPairCode()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]any{"code": code, "expires_at": expires.Unix()})
	case "pair":
		name, rest := extractFlag(args[1:], "--name")
		if len(rest) < 2 {
			fmt.Fprintln(os.Stderr, "usage: disklens-peer pair <addr> <code> [--name label]")
			os.Exit(2)
		}
		peer, err := pairWithPeer(ctx, store, rest[0], rest[1], name)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(peer)
	case "trust":
		if len(args) < 4 {
			fmt.Fprintln(os.Stderr, "usage: disklens-peer trust <name> <fingerprint> <addr>")
			os.Exit(2)
		}
		p := pairedPeer{ID: args[2], Name: args[1], Address: ensurePort(args[3])}
		if err := store.upsertPeer(p); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(p)
	case "peers":
		peers, err := store.loadPeers()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(peers)
	case "unpair":
		if len(args) < 2 {
			os.Exit(2)
		}
		if err := store.removePeer(args[1]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]bool{"ok": true})
	case "sources":
		if len(args) < 2 {
			os.Exit(2)
		}
		items, err := fetchRemoteSources(ctx, store, args[1])
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(items)
	case "pull":
		includeLive := false
		rest := make([]string, 0, len(args)-1)
		for _, a := range args[1:] {
			if a == "--include-live" {
				includeLive = true
			} else {
				rest = append(rest, a)
			}
		}
		if len(rest) < 2 {
			fmt.Fprintln(os.Stderr, "usage: disklens-peer pull <peer> <out-dir> [--include-live]")
			os.Exit(2)
		}
		files, err := pullSnapshotsWithOptions(ctx, store, rest[0], rest[1], includeLive)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]any{"files": files})
	case "scan":
		topStr, rest := extractFlag(args[1:], "--top")
		top := 100
		if topStr != "" {
			if v, perr := strconv.Atoi(topStr); perr == nil {
				top = v
			}
		}
		if len(rest) < 2 {
			fmt.Fprintln(os.Stderr, "usage: disklens-peer scan <peer> <share-id> [--top N]")
			os.Exit(2)
		}
		if err := streamRemoteScan(ctx, store, rest[0], rest[1], top, os.Stdout); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	case "service-template":
		listen, rest := extractFlag(args[1:], "--listen")
		if listen == "" {
			listen = defaultListen
		}
		snapDir, rest := extractFlag(rest, "--snapshot-dir")
		format, _ := extractFlag(rest, "--format")
		exe, _ := os.Executable()
		if exe == "" {
			exe = "disklens-peer"
		}
		if format == "systemd" {
			fmt.Print(renderSystemdUnit(exe, dataDir, listen, snapDir))
		} else {
			fmt.Print(renderLaunchdPlist(exe, dataDir, listen, snapDir))
		}
	case "install-service":
		listen, rest := extractFlag(args[1:], "--listen")
		if listen == "" {
			listen = defaultListen
		}
		snapDir, _ := extractFlag(rest, "--snapshot-dir")
		exe, err := os.Executable()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		target, err := serviceTemplatePath()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		var content string
		var activate string
		if strings.HasSuffix(target, ".plist") {
			content = renderLaunchdPlist(exe, dataDir, listen, snapDir)
			activate = "launchctl load -w " + target
		} else {
			content = renderSystemdUnit(exe, dataDir, listen, snapDir)
			activate = "systemctl --user daemon-reload && systemctl --user enable --now disklens-peer.service"
		}
		if err := os.WriteFile(target, []byte(content), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		outJSON(map[string]string{"path": target, "activate": activate})
	case "uninstall-service":
		target, err := serviceTemplatePath()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		_ = os.Remove(target)
		outJSON(map[string]any{"removed": target})
	case "serve":
		rest := args[1:]
		listen, rest := extractFlag(rest, "--listen")
		if listen == "" {
			listen = defaultListen
		}
		snapDir, rest := extractFlag(rest, "--snapshot-dir")
		for {
			spec, next := extractFlag(rest, "--share")
			if spec == "" {
				break
			}
			rest = next
			parts := strings.SplitN(spec, "=", 2)
			if len(parts) == 2 {
				if _, err := store.addShare(parts[0], parts[1]); err != nil {
					fmt.Fprintln(os.Stderr, "share error:", err)
					os.Exit(1)
				}
			}
		}
		id, err := store.ensureIdentity()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		ps := &peerServer{
			store:       store,
			id:          id,
			snapshotDir: snapDir,
			startedAt:   time.Now(),
		}
		srv := &http.Server{
			Addr:              listen,
			Handler:           ps.routes(),
			TLSConfig:         ps.tlsConfig(),
			ReadHeaderTimeout: 10 * time.Second,
		}
		go func() {
			<-ctx.Done()
			shCtx, shCancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer shCancel()
			_ = srv.Shutdown(shCtx)
		}()
		fmt.Fprintf(os.Stderr, "disklens-peer listening on %s (fingerprint %s)\n", listen, id.Fingerprint)
		if err := srv.ListenAndServeTLS("", ""); err != nil && err != http.ErrServerClosed {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	default:
		fmt.Fprintln(os.Stderr, "unknown command:", args[0])
		os.Exit(2)
	}
}
