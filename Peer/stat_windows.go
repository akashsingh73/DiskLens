//go:build windows

package main

import "os"

type inodeKey struct {
	dev uint64
	ino uint64
}

func allocatedBytes(info os.FileInfo) int64 {
	return info.Size()
}

func statDevice(string) (uint64, bool) {
	return 0, false
}

func fileDevice(os.FileInfo) (uint64, bool) {
	return 0, false
}

func fileInode(os.FileInfo) (inodeKey, bool, bool) {
	return inodeKey{}, false, false
}
