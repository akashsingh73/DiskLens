package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
)

func maskClientHint(id string) string {
	id = strings.TrimSpace(id)
	if len(id) <= 12 {
		return id
	}
	return id[:8] + "…" + id[len(id)-8:]
}

func run(ctx context.Context, args []string, out io.Writer, store vault) int {
	return runWithStdin(ctx, args, os.Stdin, out, store)
}

// The desktop receives display metadata and a public account key. Never
// include OAuth URLs, secrets, provider responses or underlying errors in stdout.
func runWithStdin(ctx context.Context, args []string, in io.Reader, out io.Writer, store vault) int {
	if len(args) < 1 {
		return 7
	}
	cmd := args[0]

	switch cmd {
	case "client-status":
		type statusEntry struct {
			Configured bool   `json:"configured"`
			Hint       string `json:"hint,omitempty"`
			Tenant     string `json:"tenant,omitempty"`
		}
		status := map[string]statusEntry{}
		for _, prov := range []string{"drive", "onedrive", "dropbox"} {
			var app oauthApp
			if err := store.load(clientVaultKey(prov), &app); err == nil && app.ID != "" {
				status[prov] = statusEntry{Configured: true, Hint: maskClientHint(app.ID), Tenant: app.Tenant}
			} else {
				status[prov] = statusEntry{Configured: false}
			}
		}
		if json.NewEncoder(out).Encode(status) != nil {
			return 5
		}
		return 0

	case "client-set":
		if len(args) < 2 || !isOAuthProvider(args[1]) {
			return 7
		}
		prov := args[1]
		var app oauthApp
		if err := json.NewDecoder(io.LimitReader(in, 65536)).Decode(&app); err != nil {
			return 6
		}
		validated, err := validateOAuthApp(prov, app)
		if err != nil {
			return 6
		}
		if err := store.save(clientVaultKey(prov), validated); err != nil {
			return 3
		}
		if json.NewEncoder(out).Encode(map[string]any{"configured": true, "hint": maskClientHint(validated.ID)}) != nil {
			return 5
		}
		return 0

	case "client-clear":
		if len(args) < 2 || !isOAuthProvider(args[1]) {
			return 7
		}
		if err := store.forget(clientVaultKey(args[1])); err != nil && !os.IsNotExist(err) {
			return 3
		}
		return 0

	case "login-s3":
		var rawCfg s3Config
		if err := json.NewDecoder(io.LimitReader(in, 65536)).Decode(&rawCfg); err != nil {
			return 6
		}
		cfg, err := normalizeS3Config(rawCfg)
		if err != nil {
			return 6
		}
		c := connection{Provider: "s3", S3: &cfg}
		client, _, err := session(ctx, c)
		if err != nil {
			return 2
		}
		if err := s3List(ctx, client, cfg, 1, nil); err != nil {
			if errors.Is(err, errAuth) {
				return 4
			}
			return 5
		}
		a, err := s3Account(cfg)
		if err != nil {
			return 5
		}
		if err := store.save(a.ID, c); err != nil {
			return 3
		}
		if json.NewEncoder(out).Encode(a) != nil {
			return 5
		}
		return 0
	}

	if len(args) < 2 {
		return 7
	}
	key := args[1]

	switch cmd {
	case "login":
		if !isOAuthProvider(key) {
			return 7
		}
		c := connection{Provider: key}
		if len(args) == 3 {
			app, err := readDesktopClient(args[2])
			if err != nil {
				return 6
			}
			c.App = app
		} else if err := store.load(clientVaultKey(key), &c.App); err != nil {
			if os.IsNotExist(err) {
				return 6
			}
			return 3
		}
		if err := authorize(ctx, &c); err != nil {
			return classifyAuthError(err)
		}
		client, tokenNow, err := session(ctx, c)
		if err != nil {
			return 2
		}
		var a account
		switch key {
		case "dropbox":
			a, err = dropboxIdentify(ctx, client)
		default:
			a, err = identify(ctx, client, key)
		}
		if err != nil {
			return 4
		}
		c.Token = tokenNow()
		if len(args) == 3 {
			if err = store.save(clientVaultKey(key), c.App); err != nil {
				return 3
			}
		}
		if err = store.save(a.ID, c); err != nil {
			return 3
		}
		if json.NewEncoder(out).Encode(a) != nil {
			return 5
		}
		return 0

	case "reset-delta":
		if !validID.MatchString(key) {
			return 7
		}
		var c connection
		if err := store.load(key, &c); err != nil {
			if os.IsNotExist(err) {
				return 4
			}
			return 3
		}
		c.DeltaToken = ""
		if err := store.save(key, c); err != nil {
			return 3
		}
		return 0

	case "forget":
		if !validID.MatchString(key) {
			return 7
		}
		if store.forget(key) != nil {
			return 3
		}
		return 0

	case "delta":
		if !validID.MatchString(key) {
			return 7
		}
		var c connection
		if err := store.load(key, &c); err != nil {
			if os.IsNotExist(err) {
				return 4
			}
			return 3
		}
		streamMode := false
		includeShared := c.SharedDrives
		for _, flag := range args[2:] {
			switch flag {
			case "--include-shared":
				includeShared = true
			case "--stream":
				streamMode = true
			}
		}
		client, tokenNow, err := session(ctx, c)
		if err != nil {
			return 4
		}
		save := func() error {
			cur := tokenNow()
			if cur != "" && c.Token != cur {
				c.Token = cur
				if err := store.save(key, c); err != nil {
					return errVault
				}
			}
			return nil
		}
		if c.Provider == "s3" {
			if c.S3 == nil {
				return 4
			}
			if streamMode {
				bw := bufio.NewWriterSize(out, 64*1024)
				emitLine := func(v any) error {
					raw, merr := json.Marshal(v)
					if merr != nil {
						return merr
					}
					raw = append(raw, '\n')
					_, werr := bw.Write(raw)
					return werr
				}
				if err := emitLine(map[string]any{"type": "meta", "mode": "full"}); err != nil {
					return 5
				}
				count := 0
				if err := s3List(ctx, client, *c.S3, 0, func(row item) error {
					count++
					return emitLine(map[string]any{"type": "item", "item": row})
				}); err != nil {
					if errors.Is(err, errAuth) {
						return 4
					}
					return 5
				}
				if err := emitLine(map[string]any{"type": "end", "count": count}); err != nil || bw.Flush() != nil {
					return 5
				}
				return 0
			}
			var items []item
			if err := s3List(ctx, client, *c.S3, 0, func(row item) error {
				items = append(items, row)
				return nil
			}); err != nil {
				if errors.Is(err, errAuth) {
					return 4
				}
				return 5
			}
			if json.NewEncoder(out).Encode(deltaBatch{Mode: "full", Items: items}) != nil {
				return 5
			}
			return 0
		}
		startDelta := c.DeltaToken
		if c.Provider == "drive" && c.SharedDrives != includeShared {
			startDelta = ""
		}
		var a account
		if c.Provider == "dropbox" {
			a, err = dropboxIdentify(ctx, client)
		} else {
			a, err = identify(ctx, client, c.Provider)
		}
		if save() != nil {
			return 3
		}
		if err != nil || a.ID != key {
			return 4
		}
		var batch deltaBatch
		var nextToken string
		if streamMode {
			bw := bufio.NewWriterSize(out, 64*1024)
			emitLine := func(v any) error {
				raw, merr := json.Marshal(v)
				if merr != nil {
					return merr
				}
				raw = append(raw, '\n')
				_, werr := bw.Write(raw)
				return werr
			}
			count := 0
			onMode := func(mode string) error {
				return emitLine(map[string]any{"type": "meta", "mode": mode})
			}
			onItem := func(it item) error {
				count++
				return emitLine(map[string]any{"type": "item", "item": it})
			}
			onDeleted := func(id string) error {
				count++
				return emitLine(map[string]any{"type": "deleted", "id": id})
			}
			if c.Provider == "dropbox" {
				nextToken, err = dropboxDeltaStream(ctx, client, startDelta, save, onMode, onItem, onDeleted)
			} else {
				nextToken, err = fetchDeltaStream(ctx, client, c.Provider, startDelta, includeShared, save, onMode, onItem, onDeleted)
			}
			if errors.Is(err, errVault) {
				return 3
			}
			if errors.Is(err, errAuth) {
				return 4
			}
			if err != nil {
				return 5
			}
			if err := emitLine(map[string]any{"type": "end", "count": count}); err != nil || bw.Flush() != nil {
				return 5
			}
		} else {
			if c.Provider == "dropbox" {
				batch, nextToken, err = dropboxDelta(ctx, client, startDelta, save)
			} else {
				batch, nextToken, err = fetchDelta(ctx, client, c.Provider, startDelta, includeShared, save)
			}
			if errors.Is(err, errVault) {
				return 3
			}
			if errors.Is(err, errAuth) {
				return 4
			}
			if err != nil {
				return 5
			}
			if json.NewEncoder(out).Encode(batch) != nil {
				return 5
			}
		}
		if cur := tokenNow(); cur != "" {
			c.Token = cur
		}
		c.DeltaToken = nextToken
		c.SharedDrives = includeShared
		if err := store.save(key, c); err != nil {
			return 3
		}
		return 0

	case "list":
		if !validID.MatchString(key) {
			return 7
		}
		var c connection
		if err := store.load(key, &c); err != nil {
			if os.IsNotExist(err) {
				return 4
			}
			return 3
		}
		client, tokenNow, err := session(ctx, c)
		if err != nil {
			return 4
		}
		save := func() error {
			cur := tokenNow()
			if cur != "" && c.Token != cur {
				c.Token = cur
				if err := store.save(key, c); err != nil {
					return errVault
				}
			}
			return nil
		}
		w := bufio.NewWriter(out)
		w.WriteString("[\n")
		first := true
		emit := func(row item) error {
			raw, err := json.Marshal(row)
			if err != nil {
				return err
			}
			if !first {
				w.WriteString(",\n")
			}
			first = false
			_, err = w.Write(raw)
			return err
		}
		if c.Provider == "s3" {
			if c.S3 == nil {
				return 4
			}
			err = s3List(ctx, client, *c.S3, 0, emit)
		} else {
			var a account
			if c.Provider == "dropbox" {
				a, err = dropboxIdentify(ctx, client)
			} else {
				a, err = identify(ctx, client, c.Provider)
			}
			if save() != nil {
				return 3
			}
			if err != nil || a.ID != key {
				return 4
			}
			includeShared := c.SharedDrives || (len(args) == 3 && args[2] == "--include-shared")
			if c.Provider == "dropbox" {
				err = dropboxList(ctx, client, save, emit)
			} else {
				err = inventoryWithOptions(ctx, client, c.Provider, includeShared, save, emit)
			}
		}
		if errors.Is(err, errVault) {
			return 3
		}
		if errors.Is(err, errAuth) {
			return 4
		}
		if err != nil {
			return 5
		}
		w.WriteString("\n]\n")
		if w.Flush() != nil {
			return 5
		}
		return 0
	}
	return 7
}

func main() {
	store, err := openVault()
	if err != nil {
		os.Exit(3)
	}
	os.Exit(run(context.Background(), os.Args[1:], os.Stdout, store))
}
