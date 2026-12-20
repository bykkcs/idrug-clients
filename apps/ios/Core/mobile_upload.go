package splithttp

import (
	"bytes"

	"github.com/xtls/xray-core/common/buf"
)

// packet-up's pipe limits payload bytes, not backing storage. Preserve the
// existing buf.Size write boundaries and backpressure, but don't pin 8 KiB
// for every small upload or stage a whole large write ahead of a blocked pipe.
func (w uploadWriter) writeMobileUpload(p []byte) (int, error) {
	written := 0
	for len(p) > 0 {
		n := min(len(p), buf.Size)
		var b *buf.Buffer
		if n <= 256 {
			// The smallest Xray pool is 2 KiB. Own the bytes until the
			// asynchronous POST consumes them, even if p gets reused.
			b = buf.FromBytes(bytes.Clone(p[:n]))
		} else {
			// NewWithSize selects the 2 KiB or 8 KiB pool.
			b = buf.NewWithSize(int32(n))
			if _, err := b.Write(p[:n]); err != nil {
				b.Release()
				return written, err
			}
		}
		// The pipe takes ownership on success and releases on failure.
		if err := w.WriteMultiBuffer(buf.MultiBuffer{b}); err != nil {
			return written, err
		}
		written += n
		p = p[n:]
	}
	return written, nil
}
