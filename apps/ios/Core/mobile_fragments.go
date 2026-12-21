package tun

import (
	"math"
	"slices"
	"sort"
	"sync"
	"time"
)

// One reassembler belongs to one PacketPort. Deadlines are ordered by the
// arrival of the first fragment. No timer or goroutine outlives the port.
type mobileReassembly struct {
	mu             sync.Mutex
	closed         bool
	packets        map[fragments]*mobileDatagram
	oldest, newest *mobileDatagram
}

const fragmentPages = math.MaxUint16/frameCap + 1

type mobileRange struct{ start, end uint16 }

type mobileDatagram struct {
	key        fragments
	since      time.Time
	prev, next *mobileDatagram

	// Allocate storage only for pages touched by received bytes. A tiny tail
	// at offset 64 KiB must not reserve the missing prefix.
	pages [fragmentPages]*[frameCap]byte
	parts []mobileRange // sorted, disjoint, adjacent ranges already merged
	size  int           // zero until the final fragment arrives
}

func (r *mobileReassembly) remove(f *mobileDatagram) {
	delete(r.packets, f.key)
	if f.prev == nil {
		r.oldest = f.next
	} else {
		f.prev.next = f.next
	}
	if f.next == nil {
		r.newest = f.prev
	} else {
		f.next.prev = f.prev
	}
	f.prev, f.next = nil, nil
}

func (r *mobileReassembly) expire(now time.Time) {
	// iOS can pause the monotonic clock in deep sleep. Check both clocks
	// so a sleep or a backwards wall-clock change cannot extend the TTL.
	for r.oldest != nil && (now.Sub(r.oldest.since) >= fragmentsTime ||
		now.UnixNano()-r.oldest.since.UnixNano() >= int64(fragmentsTime)) {
		r.remove(r.oldest)
	}
}

// prune also runs on the existing diagnostics sample when no fragments arrive.
func (r *mobileReassembly) prune() {
	r.mu.Lock()
	r.expire(time.Now())
	r.mu.Unlock()
}

func (r *mobileReassembly) close() {
	r.mu.Lock()
	r.closed = true
	r.packets, r.oldest, r.newest = nil, nil, nil
	r.mu.Unlock()
}

func (r *mobileReassembly) add(p packet) (packet, bool) {
	limit := math.MaxUint16
	if p.src.Is4() {
		limit -= ipv4HeaderSize
	}
	n := len(p.payload)
	if n == 0 || p.offset < 0 || p.offset%8 != 0 || n > limit-p.offset || p.more && n%8 != 0 {
		return p, false
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return p, false
	}
	now := time.Now()
	r.expire(now)
	// An atomic IPv6 fragment is already complete and independent of pending
	// packets with the same ID. Its input buffer is still owned by the caller.
	if p.src.Is6() && p.offset == 0 && !p.more {
		p.fragment = false
		return p, true
	}
	key := fragments{p.src, p.dst, p.proto, p.id}
	f := r.packets[key]
	if f == nil {
		if p.offset == 0 && !p.more {
			return p, false // IPv4 with neither MF nor offset is never fragmented
		}
		if len(r.packets) >= fragmentsMost {
			r.remove(r.oldest)
		}
		if r.packets == nil {
			r.packets = make(map[fragments]*mobileDatagram)
		}
		f = &mobileDatagram{key: key, since: now, prev: r.newest}
		if r.newest == nil {
			r.oldest = f
		} else {
			r.newest.next = f
		}
		r.newest = f
		r.packets[key] = f
	}

	end := p.offset + n
	beyondEnd := f.size != 0 && end > f.size
	earlyEnd := !p.more && len(f.parts) != 0 && int(f.parts[len(f.parts)-1].end) > end
	if beyondEnd || earlyEnd {
		r.remove(f)
		return p, false
	}

	part := mobileRange{uint16(p.offset), uint16(end)}
	i := sort.Search(len(f.parts), func(i int) bool { return f.parts[i].end >= part.start })
	j := i
	for j < len(f.parts) && f.parts[j].start <= part.end {
		old := f.parts[j]
		if part.start >= old.start && part.end <= old.end {
			return p, false // duplicate, keep the first copy
		}
		if old.start < part.end && part.start < old.end {
			r.remove(f) // partial overlap
			return p, false
		}
		part.start, part.end = min(old.start, part.start), max(old.end, part.end)
		j++
	}
	f.parts = slices.Replace(f.parts, i, j, part)
	if !p.more {
		f.size = end
	}
	if f.size == 0 || part.start != 0 || int(part.end) != f.size {
		f.store(p.offset, p.payload)
		return p, false
	}

	r.remove(f)
	// The completing fragment goes straight into the result. For small
	// datagrams transfer the only page without another allocation or copy.
	var data []byte
	if f.size <= frameCap {
		data = f.pages[0][:f.size:f.size]
	} else {
		data = make([]byte, f.size)
		for index, page := range f.pages {
			if page != nil {
				copy(data[index*frameCap:], page[:])
				// Recycle only pages from completed packets. Expired and
				// abandoned sets drop their references without filling a pool.
				f.pages[index] = nil
				framePool.Put(page)
			}
		}
	}
	copy(data[p.offset:], p.payload)
	p.payload, p.offset, p.more, p.fragment = data, 0, false, false
	return p, true
}

func (f *mobileDatagram) store(offset int, data []byte) {
	for len(data) > 0 {
		page := &f.pages[offset/frameCap]
		if *page == nil {
			*page = framePool.Get().(*[frameCap]byte)
		}
		n := copy((*page)[offset%frameCap:], data)
		offset, data = offset+n, data[n:]
	}
}
