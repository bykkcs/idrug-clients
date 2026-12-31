package main

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
)

// Pin both the upstream distribution and its one executable. Unrelated archive
// entries (including links and paths) are never materialised on the router.
const engineArchive = pilotDir + "engine-linux-arm64.tar.gz"
const engineArchiveDigest = "f13ce6083fe43ffbbc748a41f29d5fbc3e5cab58ce515934768b49bb0f85c570"
const engineFileDigest = "7bd010c7bb62bbabd9c73807a0e078c3f4ee7a4ee883c8dbe6535f19760edc18"
const engineMember = "sing-box-1.12.17-extended-1.5.3-linux-arm64/sing-box"
const engineFileBytes = 44499092
const engineArchiveBytes = 16208711
const engineCache = "/tmp/idrug-home-engine"

var badEngine = errors.New("Движок VPN не прошёл проверку. Сеть не изменена")
var lowMemory = errors.New("Недостаточно свободной памяти для запуска VPN")

func validEngineFile(f *os.File, size int64, digest string) bool {
	stat, err := f.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Size() != size {
		return false
	}
	hash := sha256.New()
	n, err := io.Copy(hash, io.LimitReader(f, size+1))
	return err == nil && n == size && hex.EncodeToString(hash.Sum(nil)) == digest
}

func engineAvailable() bool {
	if stat, e := os.Lstat(engineArchive); e == nil {
		return stat.Mode().IsRegular() && stat.Size() == engineArchiveBytes
	}
	stat, err := os.Stat(box)
	return err == nil && stat.Mode().IsRegular() && stat.Mode()&0111 != 0
}

func selectEngine() (string, error) {
	if _, e := os.Lstat(engineArchive); os.IsNotExist(e) {
		if !engineAvailable() {
			return "", badEngine
		}
		return box, nil
	}
	return unpackEngine(engineArchive, engineCache)
}

// Keep the compressed copy on flash. Only the opted-in device allocates
// executable pages in tmpfs. Reuse the same verified file on policy reloads.
func unpackEngine(src, dir string) (string, error) {
	info, err := os.Lstat(src)
	if err != nil || !info.Mode().IsRegular() || info.Size() != engineArchiveBytes {
		return "", badEngine
	}
	if err = os.Mkdir(dir, 0700); err != nil && !os.IsExist(err) {
		return "", lowMemory
	}
	info, err = os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0700 || !engineDirOwned(info) {
		return "", badEngine
	}
	target := filepath.Join(dir, "sing-box")
	if found, e := os.Lstat(target); e == nil {
		if !found.Mode().IsRegular() || !engineDirOwned(found) {
			return "", badEngine
		}
		current, e := os.Open(target)
		if e == nil {
			valid := found.Mode().Perm() == 0500 && validEngineFile(current, engineFileBytes, engineFileDigest)
			current.Close()
			if valid {
				return target, nil
			}
		}
	}
	if !engineRoom(dir) {
		return "", lowMemory
	}
	file, err := os.Open(src)
	if err != nil {
		return "", badEngine
	}
	defer file.Close()
	if !validEngineFile(file, engineArchiveBytes, engineArchiveDigest) {
		return "", badEngine
	}
	if _, err = file.Seek(0, io.SeekStart); err != nil {
		return "", badEngine
	}
	zipped, err := gzip.NewReader(file)
	if err != nil {
		return "", badEngine
	}
	defer zipped.Close()
	tarfile := tar.NewReader(io.LimitReader(zipped, engineFileBytes+1<<20))
	for {
		header, err := tarfile.Next()
		if err != nil {
			return "", badEngine
		}
		if header.Name != engineMember {
			continue
		}
		if header.Typeflag != tar.TypeReg || header.Size != engineFileBytes {
			return "", badEngine
		}
		temp, err := os.CreateTemp(dir, ".extract-*")
		if err != nil {
			return "", lowMemory
		}
		defer os.Remove(temp.Name())
		hash := sha256.New()
		n, err := io.Copy(io.MultiWriter(hash, temp), tarfile)
		if err != nil || n != engineFileBytes || hex.EncodeToString(hash.Sum(nil)) != engineFileDigest {
			temp.Close()
			return "", badEngine
		}
		err = temp.Chmod(0500)
		if temp.Close() != nil || err != nil || os.Rename(temp.Name(), target) != nil {
			return "", badEngine
		}
		return target, nil
	}
}

func clearEngineCache() {
	info, err := os.Lstat(engineCache)
	if err == nil && info.IsDir() && info.Mode().Perm() == 0700 && engineDirOwned(info) {
		_ = os.Remove(filepath.Join(engineCache, "sing-box"))
		_ = os.Remove(engineCache)
	}
}
