package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"time"
)

type s3Config struct {
	Endpoint     string `json:"endpoint"`
	Region       string `json:"region"`
	Bucket       string `json:"bucket"`
	Prefix       string `json:"prefix,omitempty"`
	AccessKey    string `json:"access_key"`
	SecretKey    string `json:"secret_key"`
	SessionToken string `json:"session_token,omitempty"`
	PathStyle    bool   `json:"path_style,omitempty"`
}

func normalizeS3Config(cfg s3Config) (s3Config, error) {
	cfg.Endpoint = strings.TrimRight(strings.TrimSpace(cfg.Endpoint), "/")
	cfg.Region = strings.TrimSpace(cfg.Region)
	cfg.Bucket = strings.TrimSpace(cfg.Bucket)
	cfg.Prefix = strings.TrimPrefix(strings.TrimSpace(cfg.Prefix), "/")
	cfg.AccessKey = strings.TrimSpace(cfg.AccessKey)
	cfg.SecretKey = strings.TrimSpace(cfg.SecretKey)
	cfg.SessionToken = strings.TrimSpace(cfg.SessionToken)
	if cfg.Endpoint == "" {
		if cfg.Region == "" {
			cfg.Region = "us-east-1"
		}
		cfg.Endpoint = "https://s3." + cfg.Region + ".amazonaws.com"
	}
	u, err := url.Parse(cfg.Endpoint)
	if err != nil || u.Host == "" || u.User != nil {
		return s3Config{}, errors.New("invalid S3 endpoint")
	}
	isLoopback := u.Hostname() == "127.0.0.1" || u.Hostname() == "localhost"
	if u.Scheme != "https" && !(u.Scheme == "http" && isLoopback) {
		return s3Config{}, errors.New("S3 endpoint must use HTTPS")
	}
	if cfg.Region == "" {
		cfg.Region = "auto"
	}
	if cfg.Bucket == "" || strings.ContainsAny(cfg.Bucket, "/\\ \t\r\n") {
		return s3Config{}, errors.New("invalid bucket name")
	}
	if cfg.AccessKey == "" || cfg.SecretKey == "" {
		return s3Config{}, errors.New("missing access key or secret key")
	}
	return cfg, nil
}

func s3Account(cfg s3Config) (account, error) {
	label := cfg.Bucket
	if cfg.Prefix != "" {
		label += "/" + strings.TrimSuffix(cfg.Prefix, "/")
	}
	u, _ := url.Parse(cfg.Endpoint)
	if u != nil && u.Host != "" {
		label += " · " + u.Host
	}
	identity := cfg.Endpoint + "\x00" + cfg.Bucket + "\x00" + cfg.Prefix
	return newAccount("s3", identity, label)
}

func hmacSHA256(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

func sha256Hex(data string) string {
	sum := sha256.Sum256([]byte(data))
	return hex.EncodeToString(sum[:])
}

func awsEncode(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

func canonicalQuery(vals url.Values) string {
	keys := make([]string, 0, len(vals))
	for k := range vals {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(vals))
	for _, k := range keys {
		vs := append([]string{}, vals[k]...)
		sort.Strings(vs)
		for _, v := range vs {
			parts = append(parts, awsEncode(k)+"="+awsEncode(v))
		}
	}
	return strings.Join(parts, "&")
}

func signS3Request(req *http.Request, cfg s3Config, now time.Time) {
	amzDate := now.UTC().Format("20060102T150405Z")
	dateStamp := now.UTC().Format("20060102")
	payloadHash := sha256Hex("")

	req.Host = req.URL.Host
	req.Header.Set("X-Amz-Content-Sha256", payloadHash)
	req.Header.Set("X-Amz-Date", amzDate)
	signedHeaders := "host;x-amz-content-sha256;x-amz-date"
	canonicalHeaders := fmt.Sprintf("host:%s\nx-amz-content-sha256:%s\nx-amz-date:%s\n",
		req.URL.Host, payloadHash, amzDate)
	if cfg.SessionToken != "" {
		req.Header.Set("X-Amz-Security-Token", cfg.SessionToken)
		canonicalHeaders += fmt.Sprintf("x-amz-security-token:%s\n", cfg.SessionToken)
		signedHeaders += ";x-amz-security-token"
	}

	canonicalURI := req.URL.EscapedPath()
	if canonicalURI == "" {
		canonicalURI = "/"
	}
	canonicalReq := strings.Join([]string{
		req.Method,
		canonicalURI,
		canonicalQuery(req.URL.Query()),
		canonicalHeaders,
		signedHeaders,
		payloadHash,
	}, "\n")

	scope := fmt.Sprintf("%s/%s/s3/aws4_request", dateStamp, cfg.Region)
	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		amzDate,
		scope,
		sha256Hex(canonicalReq),
	}, "\n")

	kDate := hmacSHA256([]byte("AWS4"+cfg.SecretKey), dateStamp)
	kRegion := hmacSHA256(kDate, cfg.Region)
	kService := hmacSHA256(kRegion, "s3")
	kSigning := hmacSHA256(kService, "aws4_request")
	sig := hex.EncodeToString(hmacSHA256(kSigning, stringToSign))

	auth := fmt.Sprintf("AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		cfg.AccessKey, scope, signedHeaders, sig)
	req.Header.Set("Authorization", auth)
}

func s3BuildURL(cfg s3Config, token string, maxKeys int) (string, error) {
	u, err := url.Parse(cfg.Endpoint)
	if err != nil {
		return "", err
	}
	q := url.Values{
		"list-type": {"2"},
	}
	if maxKeys > 0 {
		q.Set("max-keys", fmt.Sprintf("%d", maxKeys))
	}
	if cfg.Prefix != "" {
		q.Set("prefix", cfg.Prefix)
	}
	if token != "" {
		q.Set("continuation-token", token)
	}
	if cfg.PathStyle || strings.Contains(u.Hostname(), "127.0.0.1") || u.Hostname() == "localhost" {
		base := strings.TrimRight(u.Path, "/")
		u.Path = base + "/" + cfg.Bucket
	} else {
		u.Host = cfg.Bucket + "." + u.Host
	}
	u.RawQuery = q.Encode()
	return u.String(), nil
}

type listBucketV2Result struct {
	IsTruncated           bool   `xml:"IsTruncated"`
	NextContinuationToken string `xml:"NextContinuationToken"`
	Contents              []struct {
		Key          string `xml:"Key"`
		LastModified string `xml:"LastModified"`
		Size         int64  `xml:"Size"`
	} `xml:"Contents"`
}

func stripS3Prefix(key, prefix string) string {
	if prefix == "" {
		return key
	}
	if strings.HasSuffix(prefix, "/") {
		return strings.TrimPrefix(key, prefix)
	}
	if strings.HasPrefix(key, prefix+"/") {
		return strings.TrimPrefix(key, prefix+"/")
	}
	return key
}

func s3List(ctx context.Context, client *http.Client, cfg s3Config, maxPages int, emit func(item) error) error {
	seen := map[string]bool{}
	seenDirs := map[string]bool{}
	token := ""
	pages := 0
	for {
		if seen[token] {
			return errIncomplete
		}
		seen[token] = true
		maxKeys := 0
		if maxPages == 1 {
			maxKeys = 1
		}
		addr, err := s3BuildURL(cfg, token, maxKeys)
		if err != nil {
			return err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, addr, nil)
		if err != nil {
			return err
		}
		signS3Request(req, cfg, time.Now())
		resp, err := client.Do(req)
		if err != nil {
			return err
		}
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			resp.Body.Close()
			return errAuth
		}
		if resp.StatusCode != http.StatusOK {
			resp.Body.Close()
			return errIncomplete
		}
		var page listBucketV2Result
		err = xml.NewDecoder(resp.Body).Decode(&page)
		resp.Body.Close()
		if err != nil {
			return err
		}
		for _, obj := range page.Contents {
			if obj.Key == "" || strings.HasSuffix(obj.Key, "/") || strings.ContainsRune(obj.Key, 0) {
				continue
			}
			rel := stripS3Prefix(obj.Key, cfg.Prefix)
			if rel == "" {
				continue
			}
			if emit != nil {
				// Emit virtual directory rows so Library Inventory can browse S3 prefixes folder-by-folder.
				parts := strings.Split(rel, "/")
				if len(parts) > 1 {
					var cur strings.Builder
					for i := 0; i < len(parts)-1; i++ {
						if parts[i] == "" {
							continue
						}
						if cur.Len() > 0 {
							cur.WriteByte('/')
						}
						cur.WriteString(parts[i])
						dirPath := cur.String()
						if !seenDirs[dirPath] {
							seenDirs[dirPath] = true
							if err := emit(item{
								ID:    "dir:" + dirPath,
								Path:  dirPath,
								Size:  0,
								IsDir: true,
							}); err != nil {
								return err
							}
						}
					}
				}
				if err := emit(item{
					ID:      obj.Key,
					Path:    rel,
					ModTime: obj.LastModified,
					Size:    max(0, obj.Size),
					IsDir:   false,
				}); err != nil {
					return err
				}
			}
		}
		pages++
		if (maxPages > 0 && pages >= maxPages) || !page.IsTruncated {
			break
		}
		if page.NextContinuationToken == "" {
			return errIncomplete
		}
		token = page.NextContinuationToken
	}
	return nil
}
