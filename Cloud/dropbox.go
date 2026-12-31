package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const dropboxAPI = "https://api.dropboxapi.com/2"

func dropboxPost(ctx context.Context, c *http.Client, endpoint string, body any, into any) (int, error) {
	if !strings.HasPrefix(endpoint, dropboxAPI+"/") {
		return 0, errIncomplete
	}
	var payload []byte
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		payload = raw
	} else {
		payload = []byte("null")
	}
	for attempt := 0; attempt < 5; attempt++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
		if err != nil {
			return 0, err
		}
		req.Header.Set("Content-Type", "application/json")
		resp, err := c.Do(req)
		if err != nil {
			if isOAuthAuthError(err) {
				return http.StatusUnauthorized, errAuth
			}
			return 0, err
		}
		if resp.StatusCode == http.StatusOK {
			if into == nil {
				resp.Body.Close()
				return http.StatusOK, nil
			}
			err = json.NewDecoder(resp.Body).Decode(into)
			resp.Body.Close()
			return http.StatusOK, err
		}
		code := resp.StatusCode
		if code == http.StatusUnauthorized || code == http.StatusForbidden {
			resp.Body.Close()
			return code, errAuth
		}
		if code == http.StatusConflict {
			rawErr, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			resp.Body.Close()
			if strings.Contains(strings.ToLower(string(rawErr)), "reset") {
				return code, errDeltaReset
			}
			return code, errIncomplete
		}
		retryAfter, _ := strconv.Atoi(resp.Header.Get("Retry-After"))
		resp.Body.Close()
		if (code != http.StatusTooManyRequests && code < 500) || retryAfter > 90 || attempt == 4 {
			return code, errIncomplete
		}
		delay := max(retryAfter, 1<<attempt)
		select {
		case <-time.After(time.Duration(delay) * time.Second):
		case <-ctx.Done():
			return code, ctx.Err()
		}
	}
	return 0, errIncomplete
}

func dropboxIdentify(ctx context.Context, c *http.Client) (account, error) {
	var res struct {
		AccountID string `json:"account_id"`
		Email     string `json:"email"`
		Name      struct {
			DisplayName string `json:"display_name"`
		} `json:"name"`
	}
	if _, err := dropboxPost(ctx, c, dropboxAPI+"/users/get_current_account", nil, &res); err != nil {
		return account{}, err
	}
	label := res.Email
	if label == "" {
		label = res.Name.DisplayName
	}
	return newAccount("dropbox", res.AccountID, label)
}

type dropboxListResp struct {
	Entries *[]struct {
		Tag            string `json:".tag"`
		ID             string `json:"id"`
		Name           string `json:"name"`
		PathDisplay    string `json:"path_display"`
		PathLower      string `json:"path_lower"`
		ServerModified string `json:"server_modified"`
		Size           int64  `json:"size"`
	} `json:"entries"`
	Cursor  string `json:"cursor"`
	HasMore bool   `json:"has_more"`
}

func dropboxDelta(ctx context.Context, c *http.Client, savedCursor string, checkpoint func() error) (deltaBatch, string, error) {
	var batch deltaBatch
	cursor, err := dropboxDeltaStream(ctx, c, savedCursor, checkpoint, func(mode string) error {
		batch.Mode = mode
		return nil
	}, func(it item) error {
		batch.Items = append(batch.Items, it)
		return nil
	}, func(id string) error {
		batch.Deleted = append(batch.Deleted, id)
		return nil
	})
	if err != nil {
		return deltaBatch{}, "", err
	}
	return batch, cursor, nil
}

func dropboxDeltaStream(
	ctx context.Context,
	c *http.Client,
	savedCursor string,
	checkpoint func() error,
	onMode func(string) error,
	onItem func(item) error,
	onDeleted func(string) error,
) (string, error) {
	mode := "delta"
	if savedCursor == "" {
		mode = "full"
	}
	if onMode != nil {
		if err := onMode(mode); err != nil {
			return "", err
		}
	}
	cursor := savedCursor
	first := true
	seen := map[string]bool{}
	for {
		var page dropboxListResp
		var err error
		if first && cursor == "" {
			_, err = dropboxPost(ctx, c, dropboxAPI+"/files/list_folder", map[string]any{
				"path":            "",
				"recursive":       true,
				"include_deleted": false,
				"limit":           2000,
			}, &page)
		} else {
			if seen[cursor] {
				return "", errIncomplete
			}
			seen[cursor] = true
			_, err = dropboxPost(ctx, c, dropboxAPI+"/files/list_folder/continue", map[string]any{
				"cursor": cursor,
			}, &page)
		}
		first = false
		if e := checkpoint(); e != nil {
			return "", e
		}
		if errors.Is(err, errDeltaReset) && savedCursor != "" {
			return dropboxDeltaStream(ctx, c, "", checkpoint, onMode, onItem, onDeleted)
		}
		if err != nil {
			return "", err
		}
		if page.Entries == nil || page.Cursor == "" {
			return "", errIncomplete
		}
		for _, ent := range *page.Entries {
			rel := strings.TrimPrefix(ent.PathDisplay, "/")
			if rel == "" {
				rel = strings.TrimPrefix(ent.PathLower, "/")
			}
			if ent.Tag == "deleted" {
				delID := ent.ID
				if delID == "" {
					delID = rel
				}
				if delID != "" && onDeleted != nil {
					if err := onDeleted(delID); err != nil {
						return "", err
					}
				}
				continue
			}
			if rel == "" || strings.ContainsRune(rel, 0) {
				continue
			}
			isDir := ent.Tag == "folder"
			size := ent.Size
			if isDir {
				size = 0
			} else if size < 0 {
				return "", errIncomplete
			}
			id := ent.ID
			if id == "" {
				id = rel
			}
			if onItem != nil {
				if err := onItem(item{
					ID:      id,
					Path:    rel,
					ModTime: ent.ServerModified,
					Size:    size,
					IsDir:   isDir,
				}); err != nil {
					return "", err
				}
			}
		}
		cursor = page.Cursor
		if !page.HasMore {
			break
		}
	}
	return cursor, nil
}

func dropboxList(ctx context.Context, c *http.Client, checkpoint func() error, emit func(item) error) error {
	batch, _, err := dropboxDelta(ctx, c, "", checkpoint)
	if err != nil {
		return err
	}
	for _, row := range batch.Items {
		if err := emit(row); err != nil {
			return err
		}
	}
	return nil
}
