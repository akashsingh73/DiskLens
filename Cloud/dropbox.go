package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
)

const dropboxAPI = "https://api.dropboxapi.com/2"

func dropboxPost(ctx context.Context, c *http.Client, endpoint string, body any, into any) (int, error) {
	if !strings.HasPrefix(endpoint, dropboxAPI+"/") {
		return 0, errIncomplete
	}
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		reader = bytes.NewReader(raw)
	} else {
		reader = bytes.NewReader([]byte("null"))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, reader)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		if into == nil {
			return http.StatusOK, nil
		}
		return http.StatusOK, json.NewDecoder(resp.Body).Decode(into)
	}
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return resp.StatusCode, errAuth
	}
	if resp.StatusCode == http.StatusConflict {
		return resp.StatusCode, errDeltaReset
	}
	return resp.StatusCode, errIncomplete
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
	batch := deltaBatch{Mode: "delta"}
	if savedCursor == "" {
		batch.Mode = "full"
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
				return deltaBatch{}, "", errIncomplete
			}
			seen[cursor] = true
			_, err = dropboxPost(ctx, c, dropboxAPI+"/files/list_folder/continue", map[string]any{
				"cursor": cursor,
			}, &page)
		}
		first = false
		if e := checkpoint(); e != nil {
			return deltaBatch{}, "", e
		}
		if errors.Is(err, errDeltaReset) && savedCursor != "" {
			return dropboxDelta(ctx, c, "", checkpoint)
		}
		if err != nil {
			return deltaBatch{}, "", err
		}
		if page.Entries == nil || page.Cursor == "" {
			return deltaBatch{}, "", errIncomplete
		}
		for _, ent := range *page.Entries {
			rel := strings.TrimPrefix(ent.PathDisplay, "/")
			if rel == "" {
				rel = strings.TrimPrefix(ent.PathLower, "/")
			}
			if ent.Tag == "deleted" {
				if ent.ID != "" {
					batch.Deleted = append(batch.Deleted, ent.ID)
				} else if rel != "" {
					batch.Deleted = append(batch.Deleted, rel)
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
				return deltaBatch{}, "", errIncomplete
			}
			id := ent.ID
			if id == "" {
				id = rel
			}
			batch.Items = append(batch.Items, item{
				ID:      id,
				Path:    rel,
				ModTime: ent.ServerModified,
				Size:    size,
				IsDir:   isDir,
			})
		}
		cursor = page.Cursor
		if !page.HasMore {
			break
		}
	}
	return batch, cursor, nil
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
