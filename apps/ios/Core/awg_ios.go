//go:build ios

package main

import "github.com/amnezia-vpn/amneziawg-go/v3/device"

func init() {
	// Shrink AmneziaWG iOS Network Extension buffer pools from 1024 (~1.8 MiB) to 128 (~220 KiB)
	// and align queue depths with PacketPort (64 slots) to stay well below the 50 MiB Jetsam limit.
	device.QueueStagedSize = 64
	device.QueueOutboundSize = 128
	device.QueueInboundSize = 128
	device.QueueHandshakeSize = 64
	device.PreallocatedBuffersPerPool = 128
}
