// iDrug Connections, adapted from Xray-core 1b1647cd9ddf (MPL-2.0).
// SPDX-License-Identifier: MPL-2.0

package splithttp

import (
	"context"
	"io"
	"net/http"
	"net/http/httptrace"
	"sync"
	"sync/atomic"

	"github.com/apernet/quic-go/http3"
	"github.com/xtls/xray-core/common"
	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/mobileevents"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/signal/done"
	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
)

// interface to abstract between use of browser dialer, vs net/http
type DialerClient interface {
	IsClosed() bool

	// ctx, url, sessionId, body, uploadOnly
	OpenStream(context.Context, string, string, io.Reader, bool) (io.ReadCloser, net.Addr, net.Addr, error)

	// ctx, url, sessionId, seqStr, body, contentLength
	PostPacket(context.Context, string, string, string, buf.MultiBuffer) error
}

// implements splithttp.DialerClient in terms of direct network connections
type DefaultDialerClient struct {
	streams         streamh2.Pool
	transportConfig *Config
	client          *http.Client
	closed          atomic.Bool
	lifetime        context.Context
	cancelLifetime  context.CancelFunc
	closeOnce       sync.Once
	httpVersion     string
	h1Uploads       mobileH1Uploads
	dialUploadConn  func(ctxInner context.Context) (net.Conn, error)
}

func (c *DefaultDialerClient) IsClosed() bool {
	return c.closed.Load()
}

func (c *DefaultDialerClient) OpenStream(ctx context.Context, url string, sessionId string, body io.Reader, uploadOnly bool) (io.ReadCloser, net.Addr, net.Addr, error) {
	// this is done when the TCP/UDP connection to the server was established,
	// and we can unblock the Dial function and print correct net addresses in
	// logs
	type result struct {
		remote, local net.Addr
		err           error
	}
	ready := make(chan result, 1)
	var once sync.Once
	connecting := mobileevents.Connect.Start()
	report := func(r result) {
		once.Do(func() {
			code := 0
			if r.err == context.Canceled {
				code = -2
			} else if r.err != nil {
				code = -1
			}
			ready <- r
			mobileevents.Connect.EndContext(ctx, connecting, code)
		})
	}
	traceCtx := httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		GotConn: func(info httptrace.GotConnInfo) {
			report(result{remote: info.Conn.RemoteAddr(), local: info.Conn.LocalAddr()})
		},
	})

	method := "GET" // stream-down
	if body != nil {
		method = c.transportConfig.GetNormalizedUplinkHTTPMethod() // stream-up/one
	}
	streamCtx, streamCancel := context.WithCancel(c.requestContext(traceCtx))
	req, err := http.NewRequestWithContext(streamCtx, method, url, body)
	if err != nil {
		report(result{err: err})
		streamCancel()
		errors.LogInfoInner(ctx, err, "failed to create HTTP request for "+url)
		return nil, nil, nil, err
	}
	c.transportConfig.FillStreamRequest(req, sessionId, "")

	wrc := &WaitReadCloser{wait: done.New(), cancel: streamCancel}
	go func() {
		resp, err := c.mobileResponse(req, mobileevents.Headers, uploadOnly)
		if err != nil {
			if !uploadOnly && streamCtx.Err() == nil { // don't retire a sibling on local close
				c.closed.Store(true)
				errors.LogInfoInner(ctx, err, "failed to "+method+" "+url)
			}
			if streamCtx.Err() != nil {
				report(result{err: streamCtx.Err()})
			} else {
				report(result{err: err})
			}
			common.Close(body)
			wrc.Close()
			return
		}
		if resp.StatusCode != 200 && !uploadOnly {
			errors.LogInfo(ctx, "unexpected status ", resp.StatusCode)
		}
		if resp.StatusCode != 200 || uploadOnly { // stream-up
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close() // if it is called immediately, the upload will be interrupted also
			common.Close(body)
			wrc.Close()
			return
		}
		wrc.Set(resp.Body)
	}()

	select {
	case r := <-ready:
		if r.err != nil {
			return nil, nil, nil, r.err
		}
		if ctx.Err() == nil {
			return wrc, r.remote, r.local, nil
		}
	case <-ctx.Done():
	}
	wrc.Close()
	return nil, nil, nil, ctx.Err()
}

func (c *DefaultDialerClient) PostPacket(ctx context.Context, url string, sessionId string, seqStr string, payload buf.MultiBuffer) error {
	method := c.transportConfig.GetNormalizedUplinkHTTPMethod()
	postCtx, finish := c.mobilePostContext(ctx)
	defer finish()
	req, err := http.NewRequestWithContext(postCtx, method, url, nil)
	if err != nil {
		buf.ReleaseMulti(payload)
		return err
	}
	c.transportConfig.FillPacketRequest(req, sessionId, seqStr, payload)

	if c.httpVersion != "1.1" {
		resp, err := c.mobileResponse(req, mobileevents.Post, false)
		if err != nil {
			if postCtx.Err() == nil {
				c.closed.Store(true)
			}
			return err
		}

		_ = drainMobileReply(postCtx, resp)
		defer resp.Body.Close()

		if resp.StatusCode != 200 {
			return errors.New("bad status code:", resp.Status)
		}
	} else {
		return c.postMobileH1(req)
	}

	return nil
}

// Retiring a runtime closes active requests, raw uploads and pooled transports.
func (c *DefaultDialerClient) Close() error {
	c.closeOnce.Do(func() {
		defer forgetRuntimeClient(c)
		c.closed.Store(true)
		if c.cancelLifetime != nil {
			c.cancelLifetime()
		}
		c.streams.Close()
		c.h1Uploads.close()
		c.client.CloseIdleConnections()
		if h3Transport, ok := c.client.Transport.(*http3.Transport); ok {
			_ = h3Transport.Close()
		}
	})
	return nil
}

// The response may arrive after a stream has already been closed. Publish
// reader ownership atomically with the closed state; never expose a late body.
type WaitReadCloser struct {
	wait   *done.Instance
	cancel context.CancelFunc
	mu     sync.Mutex
	reader io.ReadCloser
	closed bool
}

func (w *WaitReadCloser) Set(rc io.ReadCloser) {
	w.mu.Lock()
	if w.closed || w.reader != nil {
		w.mu.Unlock()
		rc.Close()
		return
	}
	w.reader = rc
	w.mu.Unlock()
	w.wait.Close()
}

func (w *WaitReadCloser) Read(b []byte) (int, error) {
	<-w.wait.Wait()
	w.mu.Lock()
	rc := w.reader
	closed := w.closed
	w.mu.Unlock()
	if closed || rc == nil {
		return 0, io.ErrClosedPipe
	}
	return rc.Read(b)
}

func (w *WaitReadCloser) Close() error {
	w.mu.Lock()
	w.closed = true
	rc := w.reader
	w.reader = nil
	cancel := w.cancel
	w.cancel = nil
	w.mu.Unlock()
	w.wait.Close()
	if cancel != nil {
		cancel()
	}
	if rc != nil {
		return rc.Close()
	}
	return nil
}
