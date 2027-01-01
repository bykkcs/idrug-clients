package main

import (
	"bufio"
	"fmt"
	"io"
	"net/netip"
	"os"
	"strconv"
	"strings"
)

// OpenWrt on WR3000S v1 is little-endian. Require a listening IPv4 socket
// owned by the child itself. Never send packets to a redirect inbound.
func redirectReady(pid int, addr netip.Addr) bool {
	if pid <= 0 || !addr.Is4() {
		return false
	}
	root := "/proc/" + strconv.Itoa(pid)
	f, err := os.Open(root + "/net/tcp")
	if err != nil {
		return false
	}
	defer f.Close()
	inode := redirectSocket(f, addr)
	if inode == "" {
		return false
	}
	entries, err := os.ReadDir(root + "/fd")
	if err != nil {
		return false
	}
	for _, entry := range entries {
		if link, e := os.Readlink(root + "/fd/" + entry.Name()); e == nil && link == "socket:["+inode+"]" {
			return true
		}
	}
	return false
}
func redirectSocket(f io.Reader, addr netip.Addr) string {
	a := addr.As4()
	target := fmt.Sprintf("%02X%02X%02X%02X:%04X", a[3], a[2], a[1], a[0], 38919)
	lines := bufio.NewScanner(io.LimitReader(f, 2<<20))
	for lines.Scan() {
		fields := strings.Fields(lines.Text())
		if len(fields) > 9 && fields[1] == target && fields[3] == "0A" && fields[9] != "0" {
			return fields[9]
		}
	}
	return ""
}
