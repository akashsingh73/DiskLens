package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type archiveHeader struct {
	Format   int               `json:"format"`
	ID       string            `json:"id"`
	Name     string            `json:"name"`
	Place    string            `json:"place"`
	Project  string            `json:"project"`
	Volume   string            `json:"volume"`
	Base     string            `json:"base"`
	Identity string            `json:"identity"`
	Path     string            `json:"path"`
	Scanned  int64             `json:"scanned"`
	Capacity int64             `json:"capacity"`
	Gaps     int64             `json:"gaps"`
	Labels   map[string]string `json:"labels,omitempty"`
}

type archiveRecord struct {
	Path     string `json:"path"`
	Original string `json:"original"`
	Kind     int    `json:"kind"`
	Size     int64  `json:"size"`
	Disk     int64  `json:"disk"`
	Modified int64  `json:"modified"`
	Stamp    string `json:"stamp"`
	Multi    int    `json:"multi"`
}

// snapshotIDForShare produces a stable UUID scoped to this peer + share so
// repeated pulls cleanly update the same imported Library source instead of
// creating duplicates, matching DiskLens macOS and Qt ArchiveHeader validation.
func snapshotIDForShare(peerFP, shareID string) string {
	sum := sha256.Sum256([]byte("disklens-peer-share:" + peerFP + ":" + shareID))
	b := sum[:16]
	b[6] = (b[6] & 0x0f) | 0x50 // version 5 style
	b[8] = (b[8] & 0x3f) | 0x80 // RFC 4122 variant
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// streamShareSnapshot walks sh read-only and streams a v1 .disklens JSONL
// archive compatible with DiskLens macOS and Qt LibraryStore.importIndex.
func streamShareSnapshot(ctx context.Context, id identity, sh shareEntry, w io.Writer) error {
	root, err := canonicalDir(sh.Path)
	if err != nil {
		return err
	}
	rootDev, hasRootDev := statDevice(root)
	var records []archiveRecord
	var gaps int64

	var walk func(full, rel string) error
	walk = func(full, rel string) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		entries, err := os.ReadDir(full)
		if err != nil {
			gaps++
			return nil
		}
		for _, entry := range entries {
			if err := ctx.Err(); err != nil {
				return err
			}
			childName := entry.Name()
			if strings.ContainsRune(childName, 0) {
				continue
			}
			childFull := filepath.Join(full, childName)
			childRel := childName
			if rel != "" {
				childRel = rel + "/" + childName
			}
			info, err := os.Lstat(childFull)
			if err != nil {
				continue
			}
			mode := info.Mode()
			kind := 0
			var size, disk int64
			multi := 0
			original := ""
			if key, isMulti, ok := fileInode(info); ok {
				original = fmt.Sprintf("%d", key.ino)
				if isMulti && mode.IsRegular() {
					multi = 1
				}
			}
			switch {
			case mode&os.ModeSymlink != 0:
				kind = 4
			case info.IsDir():
				kind = 1
				disk = allocatedBytes(info)
			case mode.IsRegular():
				kind = 0
				size = info.Size()
				disk = allocatedBytes(info)
			default:
				continue
			}
			modSec := info.ModTime().Unix()
			stamp := fmt.Sprintf("%d-%d", info.ModTime().UnixNano(), size)
			records = append(records, archiveRecord{
				Path:     childRel,
				Original: original,
				Kind:     kind,
				Size:     size,
				Disk:     disk,
				Modified: modSec,
				Stamp:    stamp,
				Multi:    multi,
			})
			if info.IsDir() {
				if hasRootDev {
					if dev, ok := fileDevice(info); ok && dev != rootDev {
						continue
					}
				}
				if err := walk(childFull, childRel); err != nil {
					return err
				}
			}
		}
		return nil
	}
	if err := walk(root, ""); err != nil {
		return err
	}

	label := strings.TrimSpace(sh.Name)
	if label == "" {
		label = filepath.Base(root)
	}
	shortFP := id.Fingerprint
	if len(shortFP) > 12 {
		shortFP = shortFP[:12]
	}
	hdr := archiveHeader{
		Format:   1,
		ID:       snapshotIDForShare(id.Fingerprint, sh.ID),
		Name:     id.Name + " · " + label,
		Place:    id.Name,
		Project:  "",
		Volume:   "peer:" + shortFP + ":" + sh.ID,
		Base:     "",
		Identity: sh.ID,
		Path:     "peer://" + id.Name + "/" + label,
		Scanned:  time.Now().UnixMilli(),
		Capacity: 0,
		Gaps:     gaps,
		Labels:   map[string]string{},
	}

	bw := bufio.NewWriterSize(w, 256*1024)
	h := sha256.New()
	writeLine := func(v any) error {
		raw, err := json.Marshal(v)
		if err != nil {
			return err
		}
		raw = append(raw, '\n')
		h.Write(raw)
		_, err = bw.Write(raw)
		return err
	}
	if err := writeLine(hdr); err != nil {
		return err
	}
	for _, r := range records {
		if err := writeLine(r); err != nil {
			return err
		}
	}
	footer := fmt.Sprintf("END %d %s\n", len(records), base64.StdEncoding.EncodeToString(h.Sum(nil)))
	if _, err := bw.WriteString(footer); err != nil {
		return err
	}
	return bw.Flush()
}
