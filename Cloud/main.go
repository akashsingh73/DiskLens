package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
)

// The desktop receives display metadata and a public account key. Never
// include OAuth URLs, provider responses or underlying errors in this stream.
func run(ctx context.Context, args []string, out io.Writer, store vault) int {
	if len(args) < 2 {
		return 7
	}
	key := args[1]
	switch args[0] {
	case "login":
		c := connection{Provider: key}
		if key != "drive" && key != "onedrive" {
			return 7
		}
		if key == "drive" {
			if len(args) == 3 {
				app, err := readDesktopClient(args[2])
				if err != nil {
					return 6
				}
				c.App = app
			} else if err := store.load(desktopKey, &c.App); err != nil && !os.IsNotExist(err) {
				return 3
			}
		}
		if err := authorize(ctx, &c); err != nil {
			return classifyAuthError(err)
		}
		client, cfg, err := session(ctx, c)
		if err != nil {
			return 2
		}
		a, err := identify(ctx, client, key)
		if err != nil {
			return 4
		}
		c.Token = cfg["token"]
		if key == "drive" && len(args) == 3 {
			if err = store.save(desktopKey, c.App); err != nil {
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
		includeShared := c.SharedDrives || (len(args) == 3 && args[2] == "--include-shared")
		startDelta := c.DeltaToken
		if c.SharedDrives != includeShared {
			startDelta = ""
		}
		client, cfg, err := session(ctx, c)
		if err != nil {
			return 4
		}
		save := func() error {
			if c.Token != cfg["token"] {
				c.Token = cfg["token"]
				if err := store.save(key, c); err != nil {
					return errVault
				}
			}
			return nil
		}
		a, err := identify(ctx, client, c.Provider)
		if save() != nil {
			return 3
		}
		if err != nil || a.ID != key {
			return 4
		}
		batch, nextToken, err := fetchDelta(ctx, client, c.Provider, startDelta, includeShared, save)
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
		c.Token = cfg["token"]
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
		client, cfg, err := session(ctx, c)
		if err != nil {
			return 4
		}
		// Persist refresh-token rotation even if listing fails or is cancelled.
		save := func() error {
			if c.Token != cfg["token"] {
				c.Token = cfg["token"]
				if err := store.save(key, c); err != nil {
					return errVault
				}
			}
			return nil
		}
		a, err := identify(ctx, client, c.Provider)
		if save() != nil {
			return 3
		}
		if err != nil || a.ID != key {
			return 4
		}
		includeShared := c.SharedDrives || (len(args) == 3 && args[2] == "--include-shared")
		w := bufio.NewWriter(out)
		w.WriteString("[\n")
		first := true
		err = inventoryWithOptions(ctx, client, c.Provider, includeShared, save, func(row item) error {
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
		})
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
