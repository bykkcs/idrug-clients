package tun

import "github.com/xtls/xray-core/common/buf"

// compactMobileTail packs small writes into spare space in the previous
// retransmission buffer. A receive window counts bytes, but a 40-byte
// write can otherwise pin an entire 8 KiB buffer until the peer ACKs it.
//
// c.mu is held, the write has finished and c.release has drained full ACKs.
// PacketPort copied each original packet before returning. Only the private
// retransmission queue changes here. sndBase and all sequence numbers still
// describe the same contiguous stream, including a partially ACKed head.
func (c *tcpConn) compactMobileTail(added int) {
	q := c.sndQueue
	if len(q) < 2 || added == 0 {
		return
	}
	if _, ok := c.stack.tun.(*PacketPort); !ok {
		return
	}

	// A cumulative ACK during WriteMultiBuffer may have removed some or
	// all of the new buffers. Visit only the surviving suffix once.
	dst := max(1, len(q)-added)
	for _, b := range q[dst:] {
		prev := q[dst-1]
		if n := b.Len(); n <= buf.Size/4 && b.Cap() == buf.Size &&
			prev.Cap() == buf.Size && prev.Available() >= n {
			_, _ = prev.Write(b.Bytes())
			b.Release()
			continue
		}
		q[dst] = b
		dst++
	}
	clear(q[dst:])
	c.sndQueue = q[:dst]
}
