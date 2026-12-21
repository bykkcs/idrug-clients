package splithttp

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/xtls/xray-core/common/mobileevents"
)

// packet-up can finish its last POSTs after splitConn.Close. Give them the
// same grace as one stalled H2 write. Never time a live stream or an EOF on
// just the upload pipe. The transport owner can always stop requests sooner.
const mobilePostGrace = 20 * time.Second

type mobilePostKey struct{}

func (c *DefaultDialerClient) mobileResponse(req *http.Request, stage mobileevents.Stage, uploadOnly bool) (*http.Response, error) {
	var body *mobileH2Body
	if stream, ok := req.Body.(*mobileH2Reader); ok && c.httpVersion == "2" {
		req = req.WithContext(stream.uploadContext(req.Context()))
		if !uploadOnly && stage == mobileevents.Headers {
			body = &stream.progress
			body.group = &c.mobileSockets
		}
	}
	// A streaming uplink may legitimately receive no response until EOF.
	if uploadOnly {
		return c.client.Do(req)
	}
	start := stage.Start()
	resp, err := c.client.Do(req)
	if body != nil {
		body.finished(resp != nil)
	}
	code := -1
	if req.Context().Err() != nil {
		code = -2
	} else if resp != nil {
		code = resp.StatusCode
	}
	stage.End(start, code)
	return resp, err
}

func drainMobileReply(ctx context.Context, resp *http.Response) error {
	start := mobileevents.PostBody.Start()
	_, err := io.Copy(io.Discard, resp.Body)
	code := resp.StatusCode
	if ctx.Err() != nil {
		code = -2
	} else if err != nil {
		code = -1
	}
	mobileevents.PostBody.End(start, code)
	return err
}

type mobilePostDrain struct {
	mu      sync.Mutex
	lease   *XmuxClient
	closed  bool
	pumped  bool
	pending map[context.Context]context.CancelFunc
	timer   *time.Timer
	expired chan struct{}
	pacer   *time.Timer // owned only by the upload pump
}

func newMobilePostDrain(lease *XmuxClient) *mobilePostDrain {
	return &mobilePostDrain{expired: make(chan struct{}), lease: lease}
}

// Both the stream and pump rely on the original reservation. In particular,
// a retired client must survive long enough to submit the final buffered POST.
func (d *mobilePostDrain) finish(pump bool) {
	d.mu.Lock()
	if pump {
		d.pumped = true
	} else {
		d.closed = true
	}
	var release *XmuxClient
	if d.closed && d.pumped {
		release, d.lease = d.lease, nil
	}
	if d.closed && (!d.pumped || len(d.pending) > 0) && d.timer == nil {
		d.timer = time.AfterFunc(mobilePostGrace, d.expire)
	}
	d.stopIfDrained()
	d.mu.Unlock()
	if release != nil {
		release.DoneRunning()
	}
}

// Called with mu held. Once the pump completes no new POSTs can start.
func (d *mobilePostDrain) stopIfDrained() {
	if d.pumped && len(d.pending) == 0 && d.timer != nil {
		d.timer.Stop()
		d.timer = nil
	}
}

// Do not start a goroutine per abandoned request in a cancellation burst.
func (d *mobilePostDrain) expire() {
	d.mu.Lock()
	close(d.expired)
	pending := d.pending
	d.pending = nil
	d.mu.Unlock()
	for _, cancel := range pending {
		cancel()
	}
}

func (d *mobilePostDrain) timedOut() bool {
	select {
	case <-d.expired:
		return true
	default:
		return false
	}
}

func (d *mobilePostDrain) wait(delay time.Duration) bool {
	if delay <= 0 {
		return !d.timedOut()
	}
	if d.pacer == nil {
		d.pacer = time.NewTimer(delay)
	} else {
		d.pacer.Reset(delay)
	}
	select {
	case <-d.pacer.C:
		return !d.timedOut()
	case <-d.expired:
		d.pacer.Stop()
		return false
	}
}

func (c *DefaultDialerClient) mobilePostContext(ctx context.Context) (context.Context, func()) {
	d, ok := ctx.Value(mobilePostKey{}).(*mobilePostDrain)
	if !ok {
		return c.requestContext(ctx), func() {}
	}
	// Each new client after XMUX rotation has its own lifetime. Use that
	// owner directly, keeping the per-stream cancellation separate.
	owner := c.lifetime
	if owner == nil {
		owner = context.Background()
	}
	child, cancel := context.WithCancel(owner)
	d.mu.Lock()
	if d.timedOut() {
		cancel()
	} else {
		if d.pending == nil {
			d.pending = make(map[context.Context]context.CancelFunc)
		}
		d.pending[child] = cancel
	}
	d.mu.Unlock()
	return runtimeRequestContext{Context: context.WithoutCancel(ctx), lifetime: child}, func() {
		cancel()
		d.mu.Lock()
		delete(d.pending, child)
		d.stopIfDrained()
		d.mu.Unlock()
	}
}

// Only packet-up H1 requests use this transport. The long-lived download
// still needs its separate non-reusable connection. A sync.Pool cannot own
// sockets: GC may discard an entry without closing its runtime reservation.
const mobileH1Connections = 4
const mobileH1Idle = 30 * time.Second

type mobileH1Uploads struct {
	once      sync.Once
	transport *http.Transport
}

func (u *mobileH1Uploads) close() {
	// Either see the fully initialized transport or prevent its creation.
	u.once.Do(func() {})
	if u.transport != nil {
		u.transport.CloseIdleConnections()
	}
}

type mobileH1DialKey struct{}

func (c *DefaultDialerClient) dialMobileH1(ctx context.Context, _, _ string) (net.Conn, error) {
	// net/http detaches pending dials from request cancellation. Restore the
	// POST's drain signal for the dial and TLS handshake only, never on a
	// socket that may already have been returned to the next request.
	post, ok := ctx.Value(mobileH1DialKey{}).(context.Context)
	if !ok {
		return nil, context.Canceled
	}
	if err := post.Err(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(post, cancel)
	defer func() { stop(); cancel() }()
	conn, err := c.dialUploadConn(ctx)
	if err != nil {
		return nil, err
	}
	if tls, ok := conn.(interface{ HandshakeContext(context.Context) error }); ok {
		if err := tls.HandshakeContext(ctx); err != nil {
			conn.Close()
			return nil, err
		}
	}
	if err := ctx.Err(); err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

func (c *DefaultDialerClient) postMobileH1(req *http.Request) error {
	u := &c.h1Uploads
	u.once.Do(func() {
		var protocols http.Protocols
		protocols.SetHTTP1(true)
		u.transport = &http.Transport{
			Protocols:           &protocols,
			DialContext:         c.dialMobileH1,
			DialTLSContext:      c.dialMobileH1,
			MaxConnsPerHost:     mobileH1Connections,
			MaxIdleConnsPerHost: mobileH1Connections,
			MaxIdleConns:        mobileH1Connections,
			IdleConnTimeout:     mobileH1Idle,
			DisableCompression:  true,
		}
	})
	if u.transport == nil {
		if req.Body != nil {
			req.Body.Close()
		}
		return context.Canceled
	}
	signal := req.Context()
	if owned, ok := signal.(runtimeRequestContext); ok {
		signal = owned.lifetime
	}
	req = req.WithContext(context.WithValue(req.Context(), mobileH1DialKey{}, signal))
	// RoundTrip never follows redirects to a different host. WroteRequest now
	// fires in net/http's write loop rather than during serialization to RAM.
	start := mobileevents.Post.Start()
	resp, err := u.transport.RoundTrip(req)
	code := -1
	if signal.Err() != nil {
		code = -2
	} else if resp != nil {
		code = resp.StatusCode
	}
	mobileevents.Post.End(start, code)
	if err != nil {
		if signal.Err() != nil {
			return signal.Err()
		}
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("XHTTP upload: HTTP %d", resp.StatusCode)
	}
	return drainMobileReply(signal, resp)
}
