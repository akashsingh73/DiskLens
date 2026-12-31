package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	protocolVersion = 1
	defaultListen   = ":47821"
	pairCodeTTL     = 5 * time.Minute
	maxPairAttempts = 5
)

var validShareID = regexp.MustCompile("^[0-9a-f]{16}$")
var validFingerprint = regexp.MustCompile("^[0-9a-f]{64}$")

type peerStore struct {
	dir string
}

type identity struct {
	Name        string
	Fingerprint string
	Cert        tls.Certificate
}

type pairedPeer struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Address string `json:"address"`
	AddedAt int64  `json:"added_at"`
}

type shareEntry struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Path string `json:"path"`
}

type pairState struct {
	CodeHash  string `json:"code_hash"`
	ExpiresAt int64  `json:"expires_at"`
	Attempts  int    `json:"attempts"`
}

func openPeerStore(customDir string) (peerStore, error) {
	dir := strings.TrimSpace(customDir)
	if dir == "" {
		cfg, err := os.UserConfigDir()
		if err != nil {
			return peerStore{}, err
		}
		dir = filepath.Join(cfg, "DiskLens", "Peer")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return peerStore{}, err
	}
	return peerStore{dir: dir}, nil
}

func (s peerStore) path(name string) string {
	return filepath.Join(s.dir, name)
}

func writeAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func certFingerprint(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

func (s peerStore) ensureIdentity() (identity, error) {
	certPath := s.path("identity.crt")
	keyPath := s.path("identity.key")
	name, _ := os.Hostname()
	if name == "" {
		name = "DiskLens Computer"
	}
	if cert, err := tls.LoadX509KeyPair(certPath, keyPath); err == nil && len(cert.Certificate) > 0 {
		return identity{
			Name:        name,
			Fingerprint: certFingerprint(cert.Certificate[0]),
			Cert:        cert,
		}, nil
	}
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return identity{}, err
	}
	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return identity{}, err
	}
	now := time.Now().UTC()
	tmpl := x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   name,
			Organization: []string{"DiskLens Peer"},
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, &tmpl, &tmpl, &priv.PublicKey, priv)
	if err != nil {
		return identity{}, err
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		return identity{}, err
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	if err := writeAtomic(certPath, certPEM, 0o600); err != nil {
		return identity{}, err
	}
	if err := writeAtomic(keyPath, keyPEM, 0o600); err != nil {
		return identity{}, err
	}
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return identity{}, err
	}
	return identity{
		Name:        name,
		Fingerprint: certFingerprint(der),
		Cert:        cert,
	}, nil
}

func (s peerStore) loadPeers() ([]pairedPeer, error) {
	data, err := os.ReadFile(s.path("peers.json"))
	if os.IsNotExist(err) {
		return []pairedPeer{}, nil
	}
	if err != nil {
		return nil, err
	}
	var peers []pairedPeer
	if err := json.Unmarshal(data, &peers); err != nil {
		return nil, err
	}
	return peers, nil
}

func (s peerStore) savePeers(peers []pairedPeer) error {
	data, err := json.MarshalIndent(peers, "", "  ")
	if err != nil {
		return err
	}
	return writeAtomic(s.path("peers.json"), data, 0o600)
}

func (s peerStore) upsertPeer(p pairedPeer) error {
	p.ID = strings.ToLower(strings.TrimSpace(p.ID))
	p.Name = strings.TrimSpace(p.Name)
	if !validFingerprint.MatchString(p.ID) {
		return errors.New("invalid peer fingerprint")
	}
	if p.Name == "" {
		p.Name = "Peer " + p.ID[:8]
	}
	if p.AddedAt == 0 {
		p.AddedAt = time.Now().Unix()
	}
	peers, err := s.loadPeers()
	if err != nil {
		return err
	}
	for i := range peers {
		if peers[i].ID == p.ID {
			if p.Address != "" {
				peers[i].Address = p.Address
			}
			peers[i].Name = p.Name
			return s.savePeers(peers)
		}
	}
	peers = append(peers, p)
	return s.savePeers(peers)
}

func (s peerStore) removePeer(id string) error {
	id = strings.ToLower(strings.TrimSpace(id))
	peers, err := s.loadPeers()
	if err != nil {
		return err
	}
	out := make([]pairedPeer, 0, len(peers))
	for _, p := range peers {
		if p.ID != id {
			out = append(out, p)
		}
	}
	return s.savePeers(out)
}

func (s peerStore) isPeerTrusted(fp string) bool {
	fp = strings.ToLower(fp)
	peers, err := s.loadPeers()
	if err != nil {
		return false
	}
	for _, p := range peers {
		if subtle.ConstantTimeCompare([]byte(p.ID), []byte(fp)) == 1 {
			return true
		}
	}
	return false
}

func (s peerStore) findPeer(idOrAddr string) (pairedPeer, bool, error) {
	peers, err := s.loadPeers()
	if err != nil {
		return pairedPeer{}, false, err
	}
	key := strings.ToLower(strings.TrimSpace(idOrAddr))
	for _, p := range peers {
		if p.ID == key || strings.EqualFold(p.Address, idOrAddr) || strings.EqualFold(p.Name, idOrAddr) {
			return p, true, nil
		}
	}
	return pairedPeer{}, false, nil
}

func canonicalDir(raw string) (string, error) {
	if strings.ContainsRune(raw, 0) || strings.TrimSpace(raw) == "" {
		return "", errors.New("invalid share path")
	}
	abs, err := filepath.Abs(raw)
	if err != nil {
		return "", err
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(real)
	if err != nil || !info.IsDir() {
		return "", errors.New("shared path must be an existing directory")
	}
	return real, nil
}

func shareIDForPath(real string) string {
	sum := sha256.Sum256([]byte(real))
	return hex.EncodeToString(sum[:8])
}

func (s peerStore) loadShares() ([]shareEntry, error) {
	data, err := os.ReadFile(s.path("shares.json"))
	if os.IsNotExist(err) {
		return []shareEntry{}, nil
	}
	if err != nil {
		return nil, err
	}
	var shares []shareEntry
	if err := json.Unmarshal(data, &shares); err != nil {
		return nil, err
	}
	return shares, nil
}

func (s peerStore) saveShares(shares []shareEntry) error {
	data, err := json.MarshalIndent(shares, "", "  ")
	if err != nil {
		return err
	}
	return writeAtomic(s.path("shares.json"), data, 0o600)
}

func (s peerStore) addShare(name, rawPath string) (shareEntry, error) {
	real, err := canonicalDir(rawPath)
	if err != nil {
		return shareEntry{}, err
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = filepath.Base(real)
	}
	entry := shareEntry{
		ID:   shareIDForPath(real),
		Name: name,
		Path: real,
	}
	shares, err := s.loadShares()
	if err != nil {
		return shareEntry{}, err
	}
	for i := range shares {
		if shares[i].ID == entry.ID {
			shares[i] = entry
			return entry, s.saveShares(shares)
		}
	}
	shares = append(shares, entry)
	return entry, s.saveShares(shares)
}

func (s peerStore) removeShare(id string) error {
	shares, err := s.loadShares()
	if err != nil {
		return err
	}
	out := make([]shareEntry, 0, len(shares))
	for _, sh := range shares {
		if sh.ID != id {
			out = append(out, sh)
		}
	}
	return s.saveShares(out)
}

const pairAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

func normalizePairCode(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToUpper(strings.TrimSpace(raw)) {
		if (r >= '0' && r <= '9') || (r >= 'A' && r <= 'Z') {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func hashPairCode(normalized string) string {
	sum := sha256.Sum256([]byte("disklens-pair-v1\x00" + normalized))
	return hex.EncodeToString(sum[:])
}

func (s peerStore) createPairCode() (string, time.Time, error) {
	buf := make([]byte, 8)
	if _, err := rand.Read(buf); err != nil {
		return "", time.Time{}, err
	}
	var raw strings.Builder
	for i, b := range buf {
		if i == 4 {
			raw.WriteByte('-')
		}
		raw.WriteByte(pairAlphabet[int(b)%len(pairAlphabet)])
	}
	code := raw.String()
	expires := time.Now().Add(pairCodeTTL)
	st := pairState{
		CodeHash:  hashPairCode(normalizePairCode(code)),
		ExpiresAt: expires.Unix(),
		Attempts:  0,
	}
	data, err := json.Marshal(st)
	if err != nil {
		return "", time.Time{}, err
	}
	if err := writeAtomic(s.path("pair.json"), data, 0o600); err != nil {
		return "", time.Time{}, err
	}
	return code, expires, nil
}

func (s peerStore) verifyAndConsumePairCode(candidate string) error {
	p := s.path("pair.json")
	data, err := os.ReadFile(p)
	if err != nil {
		return errors.New("no active pairing code")
	}
	var st pairState
	if err := json.Unmarshal(data, &st); err != nil {
		_ = os.Remove(p)
		return errors.New("invalid pairing state")
	}
	if time.Now().Unix() > st.ExpiresAt {
		_ = os.Remove(p)
		return errors.New("pairing code expired")
	}
	gotHash := hashPairCode(normalizePairCode(candidate))
	if subtle.ConstantTimeCompare([]byte(gotHash), []byte(st.CodeHash)) != 1 {
		st.Attempts++
		if st.Attempts >= maxPairAttempts {
			_ = os.Remove(p)
			return errors.New("too many invalid attempts; generate a new pairing code")
		}
		if updated, merr := json.Marshal(st); merr == nil {
			_ = writeAtomic(p, updated, 0o600)
		}
		return errors.New("invalid pairing code")
	}
	if err := os.Remove(p); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}
