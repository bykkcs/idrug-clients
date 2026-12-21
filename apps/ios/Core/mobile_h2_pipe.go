package splithttp

import (
	"context"
	"io"
	"math/bits"
	"sync"
)

// An unbuffered streaming upload. Write owns src until the reader has copied
// it or either end closes. The transport can wait for data without holding an
// HTTP/2 frame buffer. Plain Read must also work if the context is rewrapped.
type mobileH2Reader struct {
	progress                mobileH2Body
	writeMu                 sync.Mutex
	mu                      sync.Mutex
	changed                 sync.Cond
	src                     []byte
	started                 bool
	observed                bool
	readClosed, writeClosed bool
}

type mobileH2Writer struct{ reader *mobileH2Reader }

func newMobileH2Pipe() (*mobileH2Reader, io.WriteCloser) {
	r := new(mobileH2Reader)
	r.changed.L = &r.mu
	return r, mobileH2Writer{r}
}

func (w mobileH2Writer) Write(src []byte) (int, error) {
	r := w.reader
	r.writeMu.Lock()
	defer r.writeMu.Unlock()
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.readClosed || r.writeClosed {
		return 0, io.ErrClosedPipe
	}
	if len(src) == 0 {
		return 0, nil
	}
	if !r.started {
		r.started = true
		r.progress.started()
	}
	r.src = src
	r.changed.Broadcast()
	for len(r.src) != 0 && !r.readClosed && !r.writeClosed {
		r.changed.Wait()
	}
	if len(r.src) != 0 {
		n := len(src) - len(r.src)
		r.src = nil
		return n, io.ErrClosedPipe
	}
	return len(src), nil
}

// Caller holds mu. Waiting never consumes a byte or acknowledges a write.
func (r *mobileH2Reader) wait() error {
	for len(r.src) == 0 && !r.readClosed && !r.writeClosed {
		r.changed.Wait()
	}
	if r.readClosed {
		return io.ErrClosedPipe
	}
	if r.writeClosed {
		return io.EOF
	}
	return nil
}

func (r *mobileH2Reader) Read(dst []byte) (int, error) {
	if len(dst) == 0 {
		return 0, nil
	}
	r.mu.Lock()
	if err := r.wait(); err != nil {
		r.mu.Unlock()
		return 0, err
	}
	n := copy(dst, r.src)
	r.src = r.src[n:]
	if len(r.src) == 0 {
		r.src = nil
		r.changed.Broadcast()
	}
	first := !r.observed
	r.observed = true
	r.mu.Unlock()
	if first {
		r.progress.read(len(dst))
	}
	return n, nil
}

func (r *mobileH2Reader) Close() error {
	r.mu.Lock()
	r.readClosed = true
	r.changed.Broadcast()
	r.mu.Unlock()
	return nil
}

func (w mobileH2Writer) Close() error {
	r := w.reader
	r.mu.Lock()
	r.writeClosed = true
	r.changed.Broadcast()
	r.mu.Unlock()
	return nil
}

// 1, 2, 4, 8, 16, 32, 64 KiB. Pool pointers to avoid reboxing a slice per
// DATA frame. Only the HTTP/2 writer acquires and releases these buffers.
var mobileH2Buffers [7]sync.Pool

type mobileH2UploadContext struct {
	context.Context
	reader *mobileH2Reader
	held   *[]byte
	end    [1]byte
}

func (r *mobileH2Reader) uploadContext(ctx context.Context) context.Context {
	return &mobileH2UploadContext{Context: ctx, reader: r}
}

func (c *mobileH2UploadContext) HTTP2UploadBuffer(maxFrame int) []byte {
	r := c.reader
	r.mu.Lock()
	err := r.wait()
	n := min(len(r.src), maxFrame, 64<<10)
	r.mu.Unlock()
	if err != nil || n <= 0 {
		// Let net/http's normal body.Read observe EOF or ErrClosedPipe.
		return c.end[:]
	}
	class := bits.Len(uint(n-1) >> 10)
	b, _ := mobileH2Buffers[class].Get().(*[]byte)
	if b == nil {
		data := make([]byte, 1024<<class)
		b = &data
	}
	c.held = b
	size := min(len(*b), maxFrame)
	return (*b)[:size:size]
}

// Close may run concurrently with flow control or a blocked write. Only the
// transport knows when the bytes have stopped being used by the framer.
func (c *mobileH2UploadContext) ReleaseHTTP2UploadBuffer() {
	if b := c.held; b != nil {
		c.held = nil
		class := bits.Len(uint(len(*b)-1) >> 10)
		mobileH2Buffers[class].Put(b)
	}
}
