package tun

import (
	"bytes"
	"errors"
	"io"
	"testing"
)

func TestMobilePacketBurstHeadroom(t *testing.T) {
	raw, err := NewTun(&Config{MTU: 1400})
	if err != nil {
		t.Fatal(err)
	}
	port := raw.(*PacketPort)
	defer port.Close()

	// Four bridge-sized uplink batches can accumulate before the TUN
	// reader gets a turn. Verify their exact contents and bounded depth.
	const size, batchSize = 1400, 32
	batch := make([]byte, size*batchSize)
	sizes := make([]uint16, batchSize)
	for i := range sizes {
		sizes[i] = size
	}
	for offset := 0; offset < inputQueueDepth; offset += batchSize {
		for i := range sizes {
			batch[i*size] = byte(offset + i)
		}
		n, total, closed := port.FeedBatch(batch, sizes)
		if closed || n != batchSize || total != size*batchSize {
			t.Fatalf("accepted=%d bytes=%d closed=%v", n, total, closed)
		}
	}
	if in, out, short := port.QueueDrops(); in != 0 || out != 0 || short != 0 {
		t.Fatalf("normal burst dropped: %d %d %d", in, out, short)
	}
	if err := port.FeedPacket(batch[:size]); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("unbounded input: %v", err)
	}
	var packet [size]byte
	for i := range inputQueueDepth {
		got, err := port.ReadPacket(packet[:])
		if err != nil || len(got) != size || got[0] != byte(i) {
			t.Fatalf("uplink packet %d: %v", i, err)
		}
	}

	// Six bridge-sized downlink bursts fit without drops, while the
	// short reserve remains available for ACKs and other small packets.
	normal := make([]byte, size)
	for i := range packetQueueDepth {
		normal[0] = byte(i)
		if err := port.WritePacket(nil, normal); err != nil {
			t.Fatalf("normal output %d: %v", i, err)
		}
	}
	if err := port.WritePacket(nil, normal); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("data consumed short reserve: %v", err)
	}
	for i := range shortReserve {
		if err := port.WritePacket(nil, []byte{0xff, byte(i)}); err != nil {
			t.Fatalf("short reserve %d: %v", i, err)
		}
	}
	if err := port.WritePacket(nil, []byte{1}); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("unbounded output: %v", err)
	}
	var out [65536]byte
	var lengths [32]uint16
	total := 0
	for total < packetQueueDepth+shortReserve {
		n := port.ReadBatch(out[:], lengths[:])
		if n <= 0 {
			t.Fatal("batch reader stalled")
		}
		offset := 0
		for i := range n {
			size := int(lengths[i])
			data := out[offset:offset+size]
			if total < packetQueueDepth {
				if size != 1400 || data[0] != byte(total) {
					t.Fatalf("data reordered at %d", total)
				}
			} else if !bytes.Equal(data, []byte{0xff, byte(total-packetQueueDepth)}) {
				t.Fatalf("short reserve reordered at %d", total)
			}
			offset += size
			total++
		}
	}
	if in, out, short := port.QueueDrops(); in != 1 || out != 2 || short != 1 {
		t.Fatalf("incorrect limit accounting: %d %d %d", in, out, short)
	}
}

func TestMobilePacketJumboDepthDoesNotGrow(t *testing.T) {
	raw, err := NewTun(&Config{MTU: 1400})
	if err != nil {
		t.Fatal(err)
	}
	port := raw.(*PacketPort)
	defer port.Close()
	jumbo := make([]byte, frameCap+1)
	for range legacyQueueDepth {
		if err := port.FeedPacket(jumbo); err != nil {
			t.Fatal(err)
		}
		if err := port.WritePacket(nil, jumbo); err != nil {
			t.Fatal(err)
		}
	}
	if err := port.FeedPacket(jumbo); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("uplink jumbo limit: %v", err)
	}
	if err := port.WritePacket(nil, jumbo); !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("downlink jumbo limit: %v", err)
	}
	accepted, _, closed := port.FeedBatch(jumbo, []uint16{uint16(len(jumbo))})
	if closed || accepted != 0 {
		t.Fatal("batch bypassed jumbo cap")
	}
	if err := port.FeedPacket(make([]byte, frameCap)); err != nil {
		t.Fatal("ordinary packet could not use extra uplink slots")
	}
	if err := port.WritePacket(nil, make([]byte, frameCap)); err != nil {
		t.Fatal("ordinary packet could not use extra downlink slots")
	}
}
