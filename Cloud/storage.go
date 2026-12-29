package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"

	"github.com/zalando/go-keyring"
)

// Rotating credentials can exceed the Windows credential limit. The OS key
// store holds one random key per account. Only authenticated ciphertext goes
// to disk. Keep all credentials outside the inventory, exports and command line.
const service = "DiskLens Cloud"
const desktopKey = "google-desktop"

var validID = regexp.MustCompile("^[0-9a-f]{64}$")
var errVault = errors.New("credential store unavailable")

var (
	keyringGet    = keyring.Get
	keyringSet    = keyring.Set
	keyringDelete = keyring.Delete
)

type vault struct{ dir string }

func openVault() (vault, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return vault{}, err
	}
	return vault{filepath.Join(dir, "DiskLens", "Connections")}, nil
}

func encryption(id string, create bool) (cipher.AEAD, bool, error) {
	created := false
	encoded, err := keyringGet(service, id)
	if errors.Is(err, keyring.ErrNotFound) && create {
		raw := make([]byte, 32)
		if _, err = rand.Read(raw); err != nil {
			return nil, false, err
		}
		encoded = base64.StdEncoding.EncodeToString(raw)
		err = keyringSet(service, id, encoded)
		if err == nil {
			created = true
		}
	}
	if err != nil {
		return nil, false, errVault
	}
	data, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(data) != 32 {
		return nil, created, errVault
	}
	block, err := aes.NewCipher(data)
	if err != nil {
		return nil, created, err
	}
	box, err := cipher.NewGCMWithRandomNonce(block)
	return box, created, err
}
func (v vault) path(id string) string { return filepath.Join(v.dir, id+".bin") }
func (v vault) load(id string, dst any) error {
	data, err := os.ReadFile(v.path(id))
	if err != nil {
		return err
	}
	box, _, err := encryption(id, false)
	if err != nil {
		return err
	}
	plain, err := box.Open(nil, nil, data, []byte(id))
	if err != nil {
		return errVault
	}
	return json.Unmarshal(plain, dst)
}
func (v vault) save(id string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(v.dir, 0700); err != nil {
		return err
	}
	box, created, err := encryption(id, true)
	if err != nil {
		if created {
			_ = keyringDelete(service, id)
		}
		return err
	}
	rollback := func() {
		if created {
			_ = keyringDelete(service, id)
		}
	}
	temp, err := os.CreateTemp(v.dir, ".new-")
	if err != nil {
		rollback()
		return err
	}
	defer os.Remove(temp.Name())
	_, err = temp.Write(box.Seal(nil, nil, data, []byte(id)))
	if e := temp.Close(); err == nil {
		err = e
	}
	if err != nil {
		rollback()
		return err
	}
	if err = os.Rename(temp.Name(), v.path(id)); err != nil {
		rollback()
		return err
	}
	return nil
}
func (v vault) forget(id string) error {
	keyErr := keyringDelete(service, id)
	if errors.Is(keyErr, keyring.ErrNotFound) {
		keyErr = nil
	}
	fileErr := os.Remove(v.path(id))
	if os.IsNotExist(fileErr) {
		fileErr = nil
	}
	return errors.Join(keyErr, fileErr)
}
