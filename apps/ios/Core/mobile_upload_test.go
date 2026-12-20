package splithttp

import (
	"bytes"
	"io"
	"testing"
	"testing/synctest"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/transport/pipe"
)

func TestMobileUploadOwnership(t *testing.T) {
	for _, size := range []int{1, 64, 256, 257, 1200, 2048, 2049, buf.Size, buf.Size + 32, 3*buf.Size + 1200} {
		read, write := pipe.New(pipe.WithoutSizeLimit())
		w := uploadWriter{write, 65536}
		src := make([]byte, size)
		for i := range src {
			src[i] = byte(i + 1)
		}
		want := bytes.Clone(src)
		if n, err := w.Write(src); n != size || err != nil {
			t.Fatalf("%d: wrote %d, %v", size, n, err)
		}
		clear(src)
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
		mb, err := read.ReadMultiBuffer()
		if err != nil {
			t.Fatal(err)
		}
		for _, b := range mb {
			n := min(len(want), buf.Size)
			if !bytes.Equal(b.Bytes(), want[:n]) {
				t.Fatalf("size %d: changed chunk boundary or retained caller's bytes", size)
			}
			if n <= 256 && b.Cap() != int32(n) || n <= 2048 && b.Cap() > 2048 {
				t.Fatalf("size %d: %d bytes retained for %d", size, b.Cap(), n)
			}
			want = want[n:]
		}
		buf.ReleaseMulti(mb)
		if len(want) != 0 {
			t.Fatal("missing data")
		}
		if _, err := read.ReadMultiBuffer(); err != io.EOF {
			t.Fatalf("expected EOF, got %v", err)
		}
	}
}

func TestMobileUploadBackpressure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		read, write := pipe.New(pipe.WithSizeLimit(0))
		w := uploadWriter{write, 65536}
		if n, err := w.Write(nil); n != 0 || err != nil {
			t.Fatal("empty write failed")
		}
		type result struct {
			n   int
			err error
		}
		done := make(chan result, 1)
		go func() {
			n, err := w.Write(make([]byte, 2*buf.Size+64))
			done <- result{n, err}
		}()
		synctest.Wait()
		select {
		case <-done:
			t.Fatal("write ignored backpressure")
		default:
		}
		mb, err := read.ReadMultiBuffer()
		if err != nil || mb.Len() != buf.Size {
			t.Fatalf("first chunk: %v, %d", err, mb.Len())
		}
		buf.ReleaseMulti(mb)
		synctest.Wait()
		read.Interrupt()
		got := <-done
		if got.n != 2*buf.Size || got.err != io.ErrClosedPipe {
			t.Fatalf("partial write: %d, %v", got.n, got.err)
		}
	})
}

// Hold the reader until the end of the burst. The default packet-up pipe
// charges 12,800 payload bytes here, well below its backpressure threshold.
func TestMobileUploadSmallBurst(t *testing.T) {
	const count, size = 200, 64
	maxPost := (&Config{}).GetNormalizedScMaxEachPostBytes().rand()
	if maxPost-buf.Size < count*size {
		t.Fatal("burst no longer fits the default pipe")
	}
	read, write := pipe.New(pipe.WithSizeLimit(maxPost - buf.Size))
	defer read.Interrupt()
	w := uploadWriter{write, maxPost}
	var packet [size]byte
	for i := range count {
		packet[0] = byte(i)
		if n, err := w.Write(packet[:]); n != size || err != nil {
			t.Fatalf("packet %d: %d bytes, %v", i, n, err)
		}
	}
	mb, err := read.ReadMultiBuffer()
	if err != nil {
		t.Fatal(err)
	}
	defer buf.ReleaseMulti(mb)
	if len(mb) != count || mb.Len() != count*size {
		t.Fatal("missing or reordered chunks")
	}
	var capacity int32
	for i, b := range mb {
		if b.Len() != size || b.Byte(0) != byte(i) {
			t.Fatalf("corrupted packet %d", i)
		}
		capacity += b.Cap()
	}
	if capacity > count*size {
		t.Fatalf("%d bytes of buffers for %d useful bytes", capacity, count*size)
	}
	t.Logf("%d bytes queued, %d bytes of buffers", mb.Len(), capacity)
}
