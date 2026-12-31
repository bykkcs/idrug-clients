package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"idrug.local/router/internal/policy"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestEngineRejectsUntrusted(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "archive")
	if err := os.WriteFile(file, []byte("bad"), 0600); err != nil {
		t.Fatal(err)
	}
	cache := filepath.Join(dir, "cache")
	if _, e := unpackEngine(file, cache); e == nil {
		t.Fatal("unverified archive")
	}
	if err := os.Truncate(file, engineArchiveBytes); err != nil {
		t.Fatal(err)
	}
	if _, e := unpackEngine(file, cache); e == nil {
		t.Fatal("incorrect digest")
	}
	if _, err := os.Stat(filepath.Join(cache, "sing-box")); !os.IsNotExist(err) {
		t.Fatal("unexpected file")
	}
}
func TestVerifiedARMEngine(t *testing.T) {
	file := os.Getenv("IDRUG_ENGINE_TEST")
	if file == "" {
		t.Skip("upstream archive was not supplied")
	}
	dir := t.TempDir()
	path, err := unpackEngine(file, filepath.Join(dir, "cache"))
	if err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	hash := sha256.New()
	_, err = io.Copy(hash, f)
	f.Close()
	if err != nil || hex.EncodeToString(hash.Sum(nil)) != engineFileDigest {
		t.Fatal("incorrect executable digest")
	}
	if again, err := unpackEngine(file, filepath.Join(dir, "cache")); err != nil || again != path {
		t.Fatal("cache mismatch")
	}
	if copyPath := os.Getenv("IDRUG_QEMU_ENGINE"); copyPath != "" {
		input, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		defer input.Close()
		output, err := os.OpenFile(copyPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0700)
		if err != nil {
			t.Fatal(err)
		}
		_, err = io.Copy(output, input)
		output.Close()
		if err != nil {
			t.Fatal(err)
		}
	}
}
func TestPilotEncryptedDNS(t *testing.T) {
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	p := pilotTestPlan(t, policy.Config{Default: "smart", Smart: smart})
	output, err := pilotConfigDNS(p, pilotTestMAC, pilotTestIP, pilotTestLAN, []byte(pilotTestOut), true)
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{"hijack-dns", "\"detour\":\"idrug-vpn\"", "cloudflare-dns.com", pilotTestIP + "/32"} {
		if !bytes.Contains(output, []byte(value)) {
			t.Fatal(value)
		}
	}
	if sample := os.Getenv("IDRUG_DNS_CONFIG"); sample != "" {
		if err := os.WriteFile(sample, output, 0600); err != nil {
			t.Fatal(err)
		}
	}
}
