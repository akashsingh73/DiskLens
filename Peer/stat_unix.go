//go:build !windows

package main

import (
	"os"
	"syscall"
)

type inodeKey struct {
	dev uint64
	ino uint64
}

func allocatedBytes(info os.FileInfo) int64 {
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		return st.Blocks * 512
	}
	return info.Size()
}

func statDevice(path string) (uint64, bool) {
	info, err := os.Lstat(path)
	if err != nil {
		return 0, false
	}
	return fileDevice(info)
}

func fileDevice(info os.FileInfo) (uint64, bool) {
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		return uint64(st.Dev), true
	}
	return 0, false
}

func fileInode(info os.FileInfo) (inodeKey, bool, bool) {
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		return inodeKey{dev: uint64(st.Dev), ino: uint64(st.Ino)}, st.Nlink > 1, true
	}
	return inodeKey{}, false, false
}
