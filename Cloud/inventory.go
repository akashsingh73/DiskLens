package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const google = "https://www.googleapis.com/drive/v3"
const graph = "https://graph.microsoft.com/v1.0"

var errAuth = errors.New("authorization required")
var errIncomplete = errors.New("incomplete metadata")

// Follow only provider pages. In particular never forward a bearer token to
// an arbitrary URL returned in an item or a next-page field.
func get(ctx context.Context, c *http.Client, address string, into any) error {
	u, err := url.Parse(address)
	if err != nil || u.Scheme != "https" || u.User != nil ||
		!(u.Host == "www.googleapis.com" && strings.HasPrefix(u.Path, "/drive/v3/") ||
			u.Host == "graph.microsoft.com" && strings.HasPrefix(u.Path, "/v1.0/")) {
		return errIncomplete
	}
	for attempt := 0; attempt < 5; attempt++ {
		req, err := http.NewRequestWithContext(ctx, "GET", address, nil)
		if err != nil {
			return err
		}
		resp, err := c.Do(req)
		if err != nil {
			return err
		}
		if resp.StatusCode == 200 {
			err = json.NewDecoder(resp.Body).Decode(into)
			resp.Body.Close()
			return err
		}
		resp.Body.Close()
		if resp.StatusCode == 401 || resp.StatusCode == 403 {
			return errAuth
		}
		if resp.StatusCode != 429 && resp.StatusCode < 500 {
			return errIncomplete
		}
		delay, _ := strconv.Atoi(resp.Header.Get("Retry-After"))
		if delay > 90 || attempt == 4 {
			return errIncomplete
		}
		delay = max(delay, 1<<attempt)
		select {
		case <-time.After(time.Duration(delay) * time.Second):
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return errIncomplete
}

func identify(ctx context.Context, c *http.Client, provider string) (account, error) {
	if provider == "drive" {
		var about struct {
			User struct{ PermissionID, EmailAddress, DisplayName string }
		}
		if err := get(ctx, c, google+"/about?fields=user(permissionId,emailAddress,displayName)", &about); err != nil {
			return account{}, err
		}
		label := about.User.EmailAddress
		if label == "" {
			label = about.User.DisplayName
		}
		return newAccount(provider, about.User.PermissionID, label)
	}
	var drive struct {
		ID, DriveType string
		Owner         struct {
			User struct{ DisplayName, Email string }
		}
	}
	if err := get(ctx, c, graph+"/me/drive?$select=id,driveType,owner", &drive); err != nil {
		return account{}, err
	}
	label := drive.Owner.User.Email
	if label == "" {
		label = strings.TrimSpace(drive.Owner.User.DisplayName + " · " + drive.DriveType)
	}
	a, err := newAccount(provider, drive.ID, label)
	if err == nil && drive.Owner.User.Email == "" {
		a.Name += " · " + a.ID[:6]
	}
	return a, err
}

type item struct {
	ID, Path, ModTime string
	Size              int64
	IsDir             bool
}
type folder struct{ id, path string }

// Page a single directory at a time. IDs, rather than rendered names, drive
// traversal so two same-named Google folders can both be explored.
func inventory(ctx context.Context, c *http.Client, provider string, checkpoint func() error, emit func(item) error) error {
	stack := []folder{{id: "root"}}
	visited := map[string]bool{}
	for len(stack) > 0 {
		parent := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		if visited[parent.id] {
			return errIncomplete
		}
		visited[parent.id] = true
		names := map[string]bool{}
		write := func(entry item) error {
			if entry.ID == "" || entry.Path == "" || entry.Size < 0 || strings.ContainsRune(entry.Path, 0) {
				return errIncomplete
			}
			name := strings.ReplaceAll(entry.Path, "/", "／")
			if name == "." || name == ".." {
				name = strings.ReplaceAll(name, ".", "．")
			}
			if names[name] {
				name += " [" + strings.ReplaceAll(entry.ID, "/", "／") + "]"
			}
			if names[name] {
				return errIncomplete
			}
			names[name] = true
			entry.Path = parent.path + name
			if entry.IsDir {
				entry.Size = 0
				stack = append(stack, folder{entry.ID, entry.Path + "/"})
			}
			return emit(entry)
		}
		seen := map[string]bool{}
		next := ""
		for {
			if seen[next] {
				return errIncomplete
			}
			seen[next] = true
			var err error
			if provider == "drive" {
				next, err = googlePage(ctx, c, parent.id, next, write)
			} else {
				next, err = microsoftPage(ctx, c, parent.id, next, write)
			}
			if e := checkpoint(); e != nil {
				return e
			}
			if err != nil {
				return err
			}
			if next == "" {
				break
			}
		}
	}
	return nil
}
func googlePage(ctx context.Context, c *http.Client, id, token string, write func(item) error) (string, error) {
	var page struct {
		Files *[]struct {
			ID, Name, ModifiedTime, MimeType string
			Size                             int64 `json:"size,string"`
		}
		IncompleteSearch bool
		NextPageToken    string
	}
	params := url.Values{"q": {fmt.Sprintf("'%s' in parents and trashed = false", strings.ReplaceAll(id, "'", "\\'"))},
		"spaces": {"drive"}, "pageSize": {"1000"}, "fields": {"incompleteSearch,nextPageToken,files(id,name,size,modifiedTime,mimeType)"}}
	if token != "" {
		params.Set("pageToken", token)
	}
	if err := get(ctx, c, google+"/files?"+params.Encode(), &page); err != nil {
		return "", err
	}
	if page.IncompleteSearch || page.Files == nil {
		return "", errIncomplete
	}
	for _, f := range *page.Files {
		if f.MimeType == "" {
			return "", errIncomplete
		}
		if err := write(item{f.ID, f.Name, f.ModifiedTime, f.Size, f.MimeType == "application/vnd.google-apps.folder"}); err != nil {
			return "", err
		}
	}
	return page.NextPageToken, nil
}
func microsoftPage(ctx context.Context, c *http.Client, id, next string, write func(item) error) (string, error) {
	var page struct {
		Value *[]struct {
			ID, Name, LastModifiedDateTime string
			Size                           int64
			Folder                         *struct{}
		}
		Next string `json:"@odata.nextLink"`
	}
	if next == "" {
		part := "root"
		if id != "root" {
			part = "items/" + url.PathEscape(id)
		}
		next = graph + "/me/drive/" + part + "/children?$select=id,name,size,lastModifiedDateTime,folder&$top=200"
	}
	if !strings.HasPrefix(next, graph+"/") {
		return "", errIncomplete
	}
	if err := get(ctx, c, next, &page); err != nil {
		return "", err
	}
	if page.Value == nil {
		return "", errIncomplete
	}
	for _, f := range *page.Value {
		if err := write(item{f.ID, f.Name, f.LastModifiedDateTime, f.Size, f.Folder != nil}); err != nil {
			return "", err
		}
	}
	return page.Next, nil
}
