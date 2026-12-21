package splithttp

import (
	"bytes"
	"context"
	"io"
	"sync"
	"testing"
	"testing/synctest"
)

type mobilePipeResult struct {
	n   int
	err error
}

func TestMobileH2PipeIdle(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		reader, writer := newMobileH2Pipe()
		defer reader.Close()
		upload := reader.uploadContext(t.Context()).(*mobileH2UploadContext)
		if n, err := writer.Write(nil); n != 0 || err != nil {
			t.Fatalf("empty write: %d %v", n, err)
		}
		src := bytes.Repeat([]byte{0x71}, (64<<10)+17)
		done := make(chan mobilePipeResult, 1)
		go func() {
			n, err := writer.Write(src)
			clear(src) // once Write returns the caller may reuse its storage
			done <- mobilePipeResult{n, err}
		}()
		for i, limit := range []int{64 << 10, 1024} {
			frame := upload.HTTP2UploadBuffer(1 << 20)
			if len(frame) != limit || upload.held == nil {
				t.Fatalf("frame %d granted %d bytes, want %d", i, len(frame), limit)
			}
			n, err := reader.Read(frame)
			if err != nil || n != []int{64 << 10, 17}[i] {
				t.Fatalf("frame %d read: %d %v", i, n, err)
			}
			synctest.Wait()
			if len(done) != i || !bytes.Equal(frame[:n], bytes.Repeat([]byte{0x71}, n)) {
				t.Fatal("write completed early or frame aliased the caller's storage")
			}
			upload.ReleaseHTTP2UploadBuffer()
		}
		if result := <-done; result.n != len(src) || result.err != nil {
			t.Fatalf("upload failed: %+v", result)
		}
		// The next iteration blocks before acquiring scratch. Neither the
		// completed payload nor the last frame may stay pinned by the pipe.
		waiting := make(chan []byte, 1)
		go func() { waiting <- upload.HTTP2UploadBuffer(64 << 10) }()
		synctest.Wait()
		if len(waiting) != 0 || upload.held != nil || reader.src != nil {
			t.Fatal("idle request retained a payload or reserved another frame")
		}
		writer.Close()
		frame := <-waiting
		if len(frame) != 1 || upload.held != nil {
			t.Fatal("close acquired scratch")
		}
		if n, err := reader.Read(frame); n != 0 || err != io.EOF {
			t.Fatalf("writer close: %d %v", n, err)
		}
		upload.ReleaseHTTP2UploadBuffer()
		upload.ReleaseHTTP2UploadBuffer() // normal completion followed by deferred cleanup
	})
}

func TestMobileH2PipeAbort(t *testing.T) {
	for _, closeReader := range []bool{false, true} {
		synctest.Test(t, func(t *testing.T) {
			reader, writer := newMobileH2Pipe()
			upload := reader.uploadContext(t.Context()).(*mobileH2UploadContext)
			src := bytes.Repeat([]byte{5}, 48<<10)
			done := make(chan mobilePipeResult, 1)
			go func() {
				n, err := writer.Write(src)
				done <- mobilePipeResult{n, err}
			}()
			frame := upload.HTTP2UploadBuffer(16 << 10)
			if len(frame) != 16<<10 {
				t.Fatalf("exceeded peer frame limit: %d", len(frame))
			}
			if n, err := reader.Read(frame); n != len(frame) || err != nil {
				t.Fatalf("first read: %d %v", n, err)
			}
			expected := io.EOF
			if closeReader {
				reader.Close()
				expected = io.ErrClosedPipe
			} else {
				writer.Close()
			}
			result := <-done
			if result.n != len(frame) || result.err != io.ErrClosedPipe || reader.src != nil {
				t.Fatalf("partial write: %+v", result)
			}
			if upload.held == nil || !bytes.Equal(frame, src[:len(frame)]) {
				t.Fatal("close recycled an in-flight DATA frame")
			}
			upload.ReleaseHTTP2UploadBuffer()
			if n, err := reader.Read(make([]byte, 1)); n != 0 || err != expected {
				t.Fatalf("read after close: %d %v", n, err)
			}
			if n, err := writer.Write(src); n != 0 || err != io.ErrClosedPipe {
				t.Fatalf("write after close: %d %v", n, err)
			}
			reader.Close()
			writer.Close()
		})
	}
}

func TestMobileH2PipeReaderClose(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		reader, writer := newMobileH2Pipe()
		defer writer.Close()
		upload := reader.uploadContext(t.Context()).(*mobileH2UploadContext)
		done := make(chan error, 1)
		go func() {
			frame := upload.HTTP2UploadBuffer(16 << 10)
			defer upload.ReleaseHTTP2UploadBuffer()
			_, err := reader.Read(frame)
			done <- err
		}()
		synctest.Wait()
		reader.Close() // HTTP reset independent of owner cancellation
		if err := <-done; err != io.ErrClosedPipe || upload.Err() != nil {
			t.Fatalf("reader close: %v, owner=%v", err, upload.Err())
		}
	})
}

func TestMobileH2PipePlainReader(t *testing.T) {
	reader, writer := newMobileH2Pipe()
	defer reader.Close()
	// A RoundTripper may wrap the context, hiding optional methods. Its
	// ordinary Read path must still make progress and serialize full writes.
	wrapped, cancel := context.WithCancel(reader.uploadContext(t.Context()))
	defer cancel()
	if _, ok := wrapped.(interface{ HTTP2UploadBuffer(int) []byte }); ok {
		t.Fatal("expected a plain context")
	}
	const writers, size = 8, 8201
	var group sync.WaitGroup
	for i := range writers {
		group.Go(func() {
			if n, err := writer.Write(bytes.Repeat([]byte{byte(i)}, size)); n != size || err != nil {
				t.Errorf("concurrent write: %d %v", n, err)
			}
		})
	}
	go func() { group.Wait(); writer.Close() }()
	data, err := io.ReadAll(reader)
	if err != nil || len(data) != writers*size {
		t.Fatalf("plain upload: %d %v", len(data), err)
	}
	var seen [writers]bool
	for off := 0; off < len(data); off += size {
		b := data[off]
		if b >= writers || seen[b] || !bytes.Equal(data[off:off+size], bytes.Repeat([]byte{b}, size)) {
			t.Fatal("interleaved or duplicate writes")
		}
		seen[b] = true
	}
}
