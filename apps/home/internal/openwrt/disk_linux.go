package openwrt

import (
	"io/fs"
	"math"
	"syscall"
)

// OpenWrt stores writable files in /overlay. Ext4 installations may only
// have a root filesystem. Use available blocks, excluding reserved space.
func diskSpace(root fs.FS) (uint64, *uint64) {
	for _, path := range []string{"overlay", "."} {
		dir, err := root.Open(path)
		if err != nil {
			continue
		}
		var stats syscall.Statfs_t
		handle, ok := dir.(interface{ Fd() uintptr })
		valid := ok && syscall.Fstatfs(int(handle.Fd()), &stats) == nil
		dir.Close()
		if !valid || stats.Bsize <= 0 || stats.Blocks == 0 || stats.Bavail > stats.Blocks {
			continue
		}
		size := uint64(stats.Bsize)
		if stats.Blocks > math.MaxUint64/size {
			continue
		}
		available := stats.Bavail * size / 1024
		return stats.Blocks * size / 1024, &available
	}
	return 0, nil
}
