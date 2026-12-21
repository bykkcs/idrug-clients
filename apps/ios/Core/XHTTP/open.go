package splithttp

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"

	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
)

// Packet-up uses net/http after Xray has negotiated TLS or REALITY.
type mobileH2Conn struct{ net.Conn }

func (mobileH2Conn) ConnectionState() tls.ConnectionState {
	return tls.ConnectionState{NegotiatedProtocol: "h2", HandshakeComplete: true}
}

func (c *DefaultDialerClient) openH2(ctx context.Context, rawURL, sessionID string, mode streamh2.Mode) (*streamh2.Stream, error) {
	tr, ok := c.client.Transport.(*http.Transport)
	if !ok {
		return nil, errors.New("XHTTP/2 requires an HTTP transport")
	}
	method := http.MethodGet
	var body io.Reader
	if mode != streamh2.Download {
		method = c.transportConfig.GetNormalizedUplinkHTTPMethod()
		// FillStreamRequest sets the streaming content type for requests with bodies.
		body = http.NoBody
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, body)
	if err != nil {
		return nil, err
	}
	c.transportConfig.FillStreamRequest(req, sessionID, "")
	return c.streams.Open(ctx, req, mode, tr)
}

func (sc *splitConn) open(ctx context.Context, dialer DialerClient, rawURL, sessionID string, mode streamh2.Mode) error {
	if c, ok := dialer.(*DefaultDialerClient); ok && c.httpVersion == "2" {
		stream, err := c.openH2(ctx, rawURL, sessionID, mode)
		if err != nil {
			return err
		}
		if mode != streamh2.Upload {
			sc.reader = stream
			sc.remoteAddr = stream.RemoteAddr()
			sc.localAddr = stream.LocalAddr()
		}
		if mode != streamh2.Download {
			sc.writer = stream
		}
		return nil
	}
	var body io.ReadCloser
	if mode != streamh2.Download {
		body, sc.writer = io.Pipe()
	}
	rc, remote, local, err := dialer.OpenStream(ctx, rawURL, sessionID, body, mode == streamh2.Upload)
	if err != nil {
		if body != nil {
			body.Close()
			sc.writer.Close()
		}
		if rc != nil {
			rc.Close()
		}
		return err
	}
	if mode == streamh2.Upload {
		sc.upload = rc
	} else {
		sc.reader = rc
		sc.remoteAddr = remote
		sc.localAddr = local
	}
	return nil
}
