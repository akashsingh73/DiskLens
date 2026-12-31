package main

import (
	"container/heap"
	"context"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Exact same 8 age band cutoffs as DiskLens/ScanTypes.swift AgeBands.
var ageLimitsDays = [7]int64{7, 30, 91, 182, 365, 730, 1826}

func ageBand(ageSeconds int64) int {
	days := ageSeconds / 86400
	for i, limit := range ageLimitsDays {
		if days < limit {
			return i
		}
	}
	return 7
}

type extTotal struct {
	Size      int64 `json:"size"`
	Allocated int64 `json:"allocated"`
	Count     int   `json:"count"`
}

type topFile struct {
	Path      string `json:"path"`
	Size      int64  `json:"size"`
	Allocated int64  `json:"allocated"`
	Modified  int64  `json:"modified"`
}

type scanNode struct {
	Name         string      `json:"name"`
	Size         int64       `json:"size"`
	Allocated    int64       `json:"allocated"`
	Files        int         `json:"files"`
	Folders      int         `json:"folders"`
	OwnSize      int64       `json:"own_size"`
	OwnAllocated int64       `json:"own_allocated"`
	OwnFiles     int         `json:"own_files"`
	Newest       int64       `json:"newest"`
	OwnNewest    int64       `json:"own_newest"`
	Hidden       bool        `json:"hidden,omitempty"`
	Unreadable   bool        `json:"unreadable,omitempty"`
	Children     []*scanNode `json:"children,omitempty"`
}

type scanReport struct {
	ShareID         string              `json:"share_id"`
	ShareName       string              `json:"share_name"`
	RootPath        string              `json:"root_path"`
	Started         int64               `json:"started"`
	DurationMs      int64               `json:"duration_ms"`
	Root            *scanNode           `json:"root"`
	Extensions      map[string]extTotal `json:"extensions"`
	AgeAllocated    [8]int64            `json:"age_allocated"`
	AgeCounts       [8]int              `json:"age_counts"`
	TopFiles        []topFile           `json:"top_files"`
	Unreadable      int                 `json:"unreadable"`
	HardLinkDupes   int                 `json:"hard_link_dupes"`
	SymlinksSkipped int                 `json:"symlinks_skipped"`
}

type scanFolderUpdate struct {
	Path         string `json:"path"`
	Name         string `json:"name"`
	Size         int64  `json:"size"`
	Allocated    int64  `json:"allocated"`
	Files        int    `json:"files"`
	Folders      int    `json:"folders"`
	OwnSize      int64  `json:"own_size"`
	OwnAllocated int64  `json:"own_allocated"`
	OwnFiles     int    `json:"own_files"`
	Newest       int64  `json:"newest"`
	OwnNewest    int64  `json:"own_newest"`
	Hidden       bool   `json:"hidden,omitempty"`
	Unreadable   bool   `json:"unreadable,omitempty"`
}

type scanEvent struct {
	Type    string            `json:"type"`
	Files   int               `json:"files,omitempty"`
	Folders int               `json:"folders,omitempty"`
	Bytes   int64             `json:"bytes,omitempty"`
	Path    string            `json:"path,omitempty"`
	Folder  *scanFolderUpdate `json:"folder,omitempty"`
	Result  *scanReport       `json:"result,omitempty"`
	Error   string            `json:"error,omitempty"`
}

type topFileHeap []topFile

func (h topFileHeap) Len() int { return len(h) }
func (h topFileHeap) Less(i, j int) bool {
	if h[i].Allocated != h[j].Allocated {
		return h[i].Allocated < h[j].Allocated
	}
	return h[i].Path > h[j].Path
}
func (h topFileHeap) Swap(i, j int) { h[i], h[j] = h[j], h[i] }
func (h *topFileHeap) Push(x any)   { *h = append(*h, x.(topFile)) }
func (h *topFileHeap) Pop() any {
	old := *h
	n := len(old)
	item := old[n-1]
	*h = old[:n-1]
	return item
}

func runReadOnlyScan(ctx context.Context, sh shareEntry, topLimit int, onProgress func(files, folders int, bytes int64, cur string)) (*scanReport, error) {
	return runReadOnlyScanStreaming(ctx, sh, topLimit, onProgress, nil)
}

func runReadOnlyScanStreaming(ctx context.Context, sh shareEntry, topLimit int, onProgress func(files, folders int, bytes int64, cur string), onFolder func(scanFolderUpdate)) (*scanReport, error) {
	if topLimit <= 0 {
		topLimit = 100
	}
	if topLimit > 2000 {
		topLimit = 2000
	}
	root, err := canonicalDir(sh.Path)
	if err != nil {
		return nil, err
	}
	start := time.Now()
	nowSec := start.Unix()
	rootDev, hasRootDev := statDevice(root)
	exts := map[string]extTotal{}
	var ageAlloc [8]int64
	var ageCount [8]int
	var top topFileHeap
	seenLinks := map[inodeKey]bool{}
	var totalFiles, totalFolders int
	var totalBytes int64
	var unreadable, hardLinkDupes, symlinksSkipped int
	lastProgress := time.Now()

	emitProgress := func(path string, force bool) {
		if onProgress == nil {
			return
		}
		if force || time.Since(lastProgress) >= 150*time.Millisecond {
			lastProgress = time.Now()
			onProgress(totalFiles, totalFolders, totalBytes, path)
		}
	}

	var walk func(full, rel, name string, depth int) (*scanNode, error)
	walk = func(full, rel, name string, depth int) (*scanNode, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		node := &scanNode{
			Name:   name,
			Hidden: strings.HasPrefix(name, ".") && name != "." && name != "..",
		}
		entries, err := os.ReadDir(full)
		if err != nil {
			node.Unreadable = true
			unreadable++
			return node, nil
		}
		emitProgress(rel, false)
		for _, entry := range entries {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			childName := entry.Name()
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
			if mode&os.ModeSymlink != 0 {
				symlinksSkipped++
				continue
			}
			if info.IsDir() {
				if hasRootDev {
					if dev, ok := fileDevice(info); ok && dev != rootDev {
						continue
					}
				}
				childNode, err := walk(childFull, childRel, childName, depth+1)
				if err != nil {
					return nil, err
				}
				node.Children = append(node.Children, childNode)
				node.Folders += 1 + childNode.Folders
				node.Files += childNode.Files
				node.Size += childNode.Size
				node.Allocated += childNode.Allocated
				if childNode.Newest > node.Newest {
					node.Newest = childNode.Newest
				}
				totalFolders++
				continue
			}
			if !mode.IsRegular() {
				continue
			}
			logical := info.Size()
			alloc := allocatedBytes(info)
			counted := true
			if key, multi, ok := fileInode(info); ok && multi {
				if seenLinks[key] {
					counted = false
					alloc = 0
					hardLinkDupes++
				} else {
					seenLinks[key] = true
				}
			}
			modSec := info.ModTime().Unix()
			node.OwnFiles++
			node.Files++
			node.OwnSize += logical
			node.Size += logical
			node.OwnAllocated += alloc
			node.Allocated += alloc
			if modSec > node.OwnNewest {
				node.OwnNewest = modSec
			}
			if modSec > node.Newest {
				node.Newest = modSec
			}
			totalFiles++
			totalBytes += alloc

			if counted {
				ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(childName), "."))
				acc := exts[ext]
				acc.Size += logical
				acc.Allocated += alloc
				acc.Count++
				exts[ext] = acc
				age := nowSec - modSec
				if age < 0 {
					age = 0
				}
				b := ageBand(age)
				ageAlloc[b] += alloc
				ageCount[b]++
				if top.Len() < topLimit || alloc > top[0].Allocated {
					heap.Push(&top, topFile{
						Path:      childRel,
						Size:      logical,
						Allocated: alloc,
						Modified:  modSec,
					})
					if top.Len() > topLimit {
						heap.Pop(&top)
					}
				}
			}
		}
		sort.Slice(node.Children, func(i, j int) bool {
			if node.Children[i].Allocated != node.Children[j].Allocated {
				return node.Children[i].Allocated > node.Children[j].Allocated
			}
			return node.Children[i].Name < node.Children[j].Name
		})
		if onFolder != nil && depth >= 1 && depth <= 2 {
			onFolder(scanFolderUpdate{
				Path:         rel,
				Name:         name,
				Size:         node.Size,
				Allocated:    node.Allocated,
				Files:        node.Files,
				Folders:      node.Folders,
				OwnSize:      node.OwnSize,
				OwnAllocated: node.OwnAllocated,
				OwnFiles:     node.OwnFiles,
				Newest:       node.Newest,
				OwnNewest:    node.OwnNewest,
				Hidden:       node.Hidden,
				Unreadable:   node.Unreadable,
			})
		}
		return node, nil
	}

	label := sh.Name
	if label == "" {
		label = filepath.Base(root)
	}
	rootNode, err := walk(root, "", label, 0)
	if err != nil {
		return nil, err
	}
	emitProgress("", true)

	topList := make([]topFile, len(top))
	copy(topList, top)
	sort.Slice(topList, func(i, j int) bool {
		if topList[i].Allocated != topList[j].Allocated {
			return topList[i].Allocated > topList[j].Allocated
		}
		return topList[i].Path < topList[j].Path
	})

	return &scanReport{
		ShareID:         sh.ID,
		ShareName:       sh.Name,
		RootPath:        root,
		Started:         nowSec,
		DurationMs:      time.Since(start).Milliseconds(),
		Root:            rootNode,
		Extensions:      exts,
		AgeAllocated:    ageAlloc,
		AgeCounts:       ageCount,
		TopFiles:        topList,
		Unreadable:      unreadable,
		HardLinkDupes:   hardLinkDupes,
		SymlinksSkipped: symlinksSkipped,
	}, nil
}
