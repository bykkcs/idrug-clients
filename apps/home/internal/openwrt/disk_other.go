//go:build !linux

package openwrt

import "io/fs"

func diskSpace(root fs.FS) (uint64, *uint64) { return 0, nil }
