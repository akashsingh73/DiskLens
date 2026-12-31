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
var errDeltaReset = errors.New("delta token expired")

// Follow only provider pages. In particular never forward a bearer token to
// an arbitrary URL returned in an item or a next-page field.
func get(ctx context.Context, c *http.Client, address string, into any) error {
	status, err := getWithStatus(ctx, c, address, into)
	if err == nil && status == http.StatusGone {
		return errDeltaReset
	}
	return err
}

func getWithStatus(ctx context.Context, c *http.Client, address string, into any) (int, error) {
	u, err := url.Parse(address)
	if err != nil || u.Scheme != "https" || u.User != nil ||
		!(u.Host == "www.googleapis.com" && strings.HasPrefix(u.Path, "/drive/v3/") ||
			u.Host == "graph.microsoft.com" && strings.HasPrefix(u.Path, "/v1.0/")) {
		return 0, errIncomplete
	}
	for attempt := 0; attempt < 5; attempt++ {
		req, err := http.NewRequestWithContext(ctx, "GET", address, nil)
		if err != nil {
			return 0, err
		}
		resp, err := c.Do(req)
		if err != nil {
			if isOAuthAuthError(err) {
				return http.StatusUnauthorized, errAuth
			}
			return 0, err
		}
		if resp.StatusCode == http.StatusOK {
			err = json.NewDecoder(resp.Body).Decode(into)
			resp.Body.Close()
			return http.StatusOK, err
		}
		code := resp.StatusCode
		resp.Body.Close()
		if code == http.StatusGone {
			return code, nil
		}
		if code == http.StatusUnauthorized || code == http.StatusForbidden {
			return code, errAuth
		}
		if code != http.StatusTooManyRequests && code < 500 {
			return code, errIncomplete
		}
		delay, _ := strconv.Atoi(resp.Header.Get("Retry-After"))
		if delay > 90 || attempt == 4 {
			return code, errIncomplete
		}
		delay = max(delay, 1<<attempt)
		select {
		case <-time.After(time.Duration(delay) * time.Second):
		case <-ctx.Done():
			return code, ctx.Err()
		}
	}
	return 0, errIncomplete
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
	return inventoryWithOptions(ctx, c, provider, false, checkpoint, emit)
}

func inventoryWithOptions(ctx context.Context, c *http.Client, provider string, includeShared bool, checkpoint func() error, emit func(item) error) error {
	stack := []folder{{id: "root"}}
	if provider == "drive" && includeShared {
		drives, err := googleSharedDrives(ctx, c)
		if err != nil {
			return err
		}
		for _, d := range drives {
			stack = append(stack, d)
		}
	}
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
				next, err = googlePage(ctx, c, parent.id, next, includeShared, write)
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

func googleSharedDrives(ctx context.Context, c *http.Client) ([]folder, error) {
	var out []folder
	seen := map[string]bool{}
	names := map[string]bool{}
	next := ""
	for {
		if seen[next] {
			return nil, errIncomplete
		}
		seen[next] = true
		var page struct {
			Drives *[]struct {
				ID, Name string
			}
			NextPageToken string
		}
		params := url.Values{"pageSize": {"100"}, "fields": {"nextPageToken,drives(id,name)"}}
		if next != "" {
			params.Set("pageToken", next)
		}
		if err := get(ctx, c, google+"/drives?"+params.Encode(), &page); err != nil {
			return nil, err
		}
		if page.Drives == nil {
			return nil, errIncomplete
		}
		for _, d := range *page.Drives {
			if d.ID == "" || d.Name == "" {
				return nil, errIncomplete
			}
			safe := strings.ReplaceAll(d.Name, "/", "／")
			if names[safe] {
				safe += " [" + strings.ReplaceAll(d.ID, "/", "／") + "]"
			}
			names[safe] = true
			out = append(out, folder{id: d.ID, path: "Shared Drives/" + safe + "/"})
		}
		if page.NextPageToken == "" {
			break
		}
		next = page.NextPageToken
	}
	return out, nil
}

func googlePage(ctx context.Context, c *http.Client, id, token string, includeShared bool, write func(item) error) (string, error) {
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
	if includeShared {
		params.Set("supportsAllDrives", "true")
		params.Set("includeItemsFromAllDrives", "true")
	}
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

type deltaBatch struct {
	Mode    string   `json:"mode"`
	Items   []item   `json:"items"`
	Deleted []string `json:"deleted,omitempty"`
}

func googleStartToken(ctx context.Context, c *http.Client, includeShared bool) (string, error) {
	var res struct {
		StartPageToken string
	}
	params := url.Values{"fields": {"startPageToken"}}
	if includeShared {
		params.Set("supportsAllDrives", "true")
	}
	if err := get(ctx, c, google+"/changes/startPageToken?"+params.Encode(), &res); err != nil {
		return "", err
	}
	return res.StartPageToken, nil
}

func sanitizeCloudName(raw string) string {
	name := strings.ReplaceAll(raw, "/", "／")
	if name == "." || name == ".." {
		name = strings.ReplaceAll(name, ".", "．")
	}
	return name
}

type googleParentInfo struct {
	name    string
	parent  string
	driveID string
}

func resolveGooglePath(
	ctx context.Context,
	c *http.Client,
	id, name, parent, driveID string,
	includeShared bool,
	cache map[string]googleParentInfo,
	sharedNames map[string]string,
) string {
	parts := []string{sanitizeCloudName(name)}
	cur := parent
	seen := map[string]bool{id: true}
	for cur != "" && cur != "root" && !seen[cur] {
		seen[cur] = true
		if sharedPrefix, ok := sharedNames[cur]; ok {
			parts = append(parts, strings.TrimSuffix(sharedPrefix, "/"))
			cur = ""
			break
		}
		meta, ok := cache[cur]
		if !ok {
			var fetched struct {
				ID, Name, DriveID string
				Parents           []string
			}
			params := url.Values{"fields": {"id,name,parents,driveId"}}
			if includeShared {
				params.Set("supportsAllDrives", "true")
			}
			if err := get(ctx, c, google+"/files/"+url.PathEscape(cur)+"?"+params.Encode(), &fetched); err != nil || fetched.Name == "" {
				break
			}
			nextParent := ""
			if len(fetched.Parents) > 0 {
				nextParent = fetched.Parents[0]
			}
			meta = googleParentInfo{name: fetched.Name, parent: nextParent, driveID: fetched.DriveID}
			cache[cur] = meta
		}
		parts = append(parts, sanitizeCloudName(meta.name))
		if driveID == "" {
			driveID = meta.driveID
		}
		cur = meta.parent
	}
	// If the root ancestor was a Shared Drive ID that wasn't already added above.
	if cur != "root" && driveID != "" {
		if sharedPrefix, ok := sharedNames[driveID]; ok {
			last := parts[len(parts)-1]
			trimmed := strings.TrimSuffix(sharedPrefix, "/")
			if last != trimmed {
				parts = append(parts, trimmed)
			}
		}
	}
	for i, j := 0, len(parts)-1; i < j; i, j = i+1, j-1 {
		parts[i], parts[j] = parts[j], parts[i]
	}
	return strings.Join(parts, "/")
}

func fetchDelta(ctx context.Context, c *http.Client, provider, savedToken string, includeShared bool, checkpoint func() error) (deltaBatch, string, error) {
	var batch deltaBatch
	next, err := fetchDeltaStream(ctx, c, provider, savedToken, includeShared, checkpoint, func(mode string) error {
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
	return batch, next, nil
}

func fetchDeltaStream(
	ctx context.Context,
	c *http.Client,
	provider, savedToken string,
	includeShared bool,
	checkpoint func() error,
	onMode func(string) error,
	onItem func(item) error,
	onDeleted func(string) error,
) (string, error) {
	if provider == "drive" {
		if savedToken == "" {
			token, err := googleStartToken(ctx, c, includeShared)
			if err != nil {
				return "", err
			}
			if onMode != nil {
				if err := onMode("full"); err != nil {
					return "", err
				}
			}
			if err = inventoryWithOptions(ctx, c, provider, includeShared, checkpoint, func(row item) error {
				if onItem != nil {
					return onItem(row)
				}
				return nil
			}); err != nil {
				return "", err
			}
			return token, nil
		}
		if onMode != nil {
			if err := onMode("delta"); err != nil {
				return "", err
			}
		}
		parentCache := map[string]googleParentInfo{}
		sharedNames := map[string]string{}
		if includeShared {
			if drives, derr := googleSharedDrives(ctx, c); derr == nil {
				for _, d := range drives {
					sharedNames[d.id] = d.path
				}
			}
		}
		type rawChange struct {
			id, name, modTime, parent, driveID string
			size                               int64
			isDir                              bool
		}
		var rawItems []rawChange
		seen := map[string]bool{}
		pageToken := savedToken
		newStart := ""
		for {
			if seen[pageToken] {
				return "", errIncomplete
			}
			seen[pageToken] = true
			var page struct {
				Changes *[]struct {
					FileID  string
					Removed bool
					File    *struct {
						ID, Name, ModifiedTime, MimeType, DriveID string
						Parents                                   []string
						Trashed                                   bool
						Size                                      int64 `json:"size,string"`
					}
				}
				NextPageToken     string
				NewStartPageToken string
			}
			params := url.Values{
				"pageToken": {pageToken},
				"pageSize":  {"1000"},
				"fields":    {"nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,size,modifiedTime,mimeType,trashed,parents,driveId))"},
			}
			if includeShared {
				params.Set("supportsAllDrives", "true")
				params.Set("includeItemsFromAllDrives", "true")
			} else {
				params.Set("restrictToMyDrive", "true")
			}
			err := get(ctx, c, google+"/changes?"+params.Encode(), &page)
			if e := checkpoint(); e != nil {
				return "", e
			}
			if errors.Is(err, errDeltaReset) && savedToken != "" {
				return fetchDeltaStream(ctx, c, provider, "", includeShared, checkpoint, onMode, onItem, onDeleted)
			}
			if err != nil {
				return "", err
			}
			if page.Changes == nil {
				return "", errIncomplete
			}
			for _, ch := range *page.Changes {
				if ch.Removed || ch.File == nil || ch.File.Trashed {
					if ch.FileID != "" && onDeleted != nil {
						if err := onDeleted(ch.FileID); err != nil {
							return "", err
						}
					}
					continue
				}
				f := ch.File
				if f.ID == "" || f.Name == "" || f.MimeType == "" || f.Size < 0 {
					return "", errIncomplete
				}
				isDir := f.MimeType == "application/vnd.google-apps.folder"
				size := f.Size
				if isDir {
					size = 0
				}
				parent := ""
				if len(f.Parents) > 0 {
					parent = f.Parents[0]
				}
				if isDir {
					parentCache[f.ID] = googleParentInfo{name: f.Name, parent: parent, driveID: f.DriveID}
				}
				rawItems = append(rawItems, rawChange{
					id: f.ID, name: f.Name, modTime: f.ModifiedTime,
					parent: parent, driveID: f.DriveID, size: size, isDir: isDir,
				})
			}
			if page.NewStartPageToken != "" {
				newStart = page.NewStartPageToken
			}
			if page.NextPageToken == "" {
				break
			}
			pageToken = page.NextPageToken
		}
		if newStart == "" {
			return "", errIncomplete
		}
		for _, r := range rawItems {
			resolved := resolveGooglePath(ctx, c, r.id, r.name, r.parent, r.driveID, includeShared, parentCache, sharedNames)
			if onItem != nil {
				if err := onItem(item{r.id, resolved, r.modTime, r.size, r.isDir}); err != nil {
					return "", err
				}
			}
		}
		return newStart, nil
	}

	// OneDrive delta uses @odata.deltaLink stored inside the encrypted connection vault.
	mode := "delta"
	if savedToken == "" {
		mode = "full"
	}
	if onMode != nil {
		if err := onMode(mode); err != nil {
			return "", err
		}
	}
	next := savedToken
	if next == "" {
		next = graph + "/me/drive/root/delta?$select=id,name,size,lastModifiedDateTime,folder,parentReference,deleted"
	}
	seen := map[string]bool{}
	deltaLink := ""
	for {
		if !strings.HasPrefix(next, graph+"/") || seen[next] {
			return "", errIncomplete
		}
		seen[next] = true
		var page struct {
			Value *[]struct {
				ID, Name, LastModifiedDateTime string
				Size                           int64
				Folder                         *struct{}
				Root                           *struct{}
				Deleted                        *struct{}
				ParentReference                *struct {
					Path string
				}
			}
			Next  string `json:"@odata.nextLink"`
			Delta string `json:"@odata.deltaLink"`
		}
		err := get(ctx, c, next, &page)
		if e := checkpoint(); e != nil {
			return "", e
		}
		if errors.Is(err, errDeltaReset) && savedToken != "" {
			return fetchDeltaStream(ctx, c, provider, "", includeShared, checkpoint, onMode, onItem, onDeleted)
		}
		if err != nil {
			return "", err
		}
		if page.Value == nil {
			return "", errIncomplete
		}
		for _, f := range *page.Value {
			if f.ID == "" {
				return "", errIncomplete
			}
			if f.Root != nil {
				continue
			}
			if f.Deleted != nil {
				if onDeleted != nil {
					if err := onDeleted(f.ID); err != nil {
						return "", err
					}
				}
				continue
			}
			if f.Name == "" || f.Size < 0 {
				return "", errIncomplete
			}
			isDir := f.Folder != nil
			size := f.Size
			if isDir {
				size = 0
			}
			rel := strings.ReplaceAll(f.Name, "/", "／")
			if f.ParentReference != nil {
				if idx := strings.Index(f.ParentReference.Path, "root:"); idx >= 0 {
					prefix := strings.Trim(f.ParentReference.Path[idx+len("root:"):], "/")
					if prefix != "" {
						rel = prefix + "/" + rel
					}
				}
			}
			if onItem != nil {
				if err := onItem(item{f.ID, rel, f.LastModifiedDateTime, size, isDir}); err != nil {
					return "", err
				}
			}
		}
		if page.Delta != "" {
			deltaLink = page.Delta
		}
		if page.Next == "" {
			break
		}
		next = page.Next
	}
	if deltaLink == "" {
		return "", errIncomplete
	}
	return deltaLink, nil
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
