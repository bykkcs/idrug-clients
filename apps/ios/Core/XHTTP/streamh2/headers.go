package streamh2

import (
	"bytes"
	"errors"
	"net/http"
	"net/textproto"
	"strings"

	"golang.org/x/net/http/httpguts"
	"golang.org/x/net/http2/hpack"
)

const requestListLimit = 64 << 10

var (
	errInvalidRequestHeaders = errors.New("streamh2: invalid request headers")
	errRequestListLimit      = errors.New("streamh2: request headers exceed 64 KiB")
)

// Each request is independent, so concurrent streams can encode before
// acquiring the socket's writer lock. Peer limits apply to the decoded list.
func encodeHeaders(req *http.Request) (block []byte, listBytes uint32, err error) {
	if req == nil || req.URL == nil || req.RequestURI != "" || req.ContentLength > 0 || len(req.Trailer) != 0 {
		return nil, 0, errInvalidRequestHeaders
	}
	u := req.URL
	if u.Scheme != "https" && u.Scheme != "http" || u.Opaque != "" || u.User != nil {
		return nil, 0, errInvalidRequestHeaders
	}
	host := req.Host
	if host == "" {
		host = u.Host
	}
	method := req.Method
	if method == "" {
		method = "GET"
	}
	if len(method) > requestListLimit || len(host) > requestListLimit || len(u.Path) > requestListLimit ||
		len(u.RawPath) > requestListLimit || len(u.RawQuery) > requestListLimit {
		return nil, 0, errRequestListLimit
	}
	host, err = httpguts.PunycodeHostPort(host)
	if err != nil || host == "" || !httpguts.ValidHostHeader(host) || !httpguts.ValidHeaderFieldName(method) || method == "CONNECT" {
		return nil, 0, errInvalidRequestHeaders
	}
	path := u.RequestURI()
	if !(strings.HasPrefix(path, "/") || path == "*" && method == "OPTIONS") ||
		!httpguts.ValidHeaderFieldValue(path) || strings.ContainsAny(path, " \t#") {
		return nil, 0, errInvalidRequestHeaders
	}

	var out bytes.Buffer
	enc := hpack.NewEncoder(&out)
	enc.SetMaxDynamicTableSize(0)
	write := func(name, value string) error {
		// Check in native integers before narrowing to HPACK's uint32.
		size := len(name) + len(value) + 32
		if size > requestListLimit-int(listBytes) {
			return errRequestListLimit
		}
		listBytes += uint32(size)
		return enc.WriteField(hpack.HeaderField{
			Name: name, Value: value,
			Sensitive: name == "cookie" || name == "authorization" || name == "proxy-authorization",
		})
	}
	for _, field := range [][2]string{{":authority", host}, {":method", method}, {":path", path}, {":scheme", u.Scheme}} {
		if err := write(field[0], field[1]); err != nil {
			return nil, 0, err
		}
	}

	var userAgent, encoding bool
	for key, values := range req.Header {
		if len(key) > requestListLimit {
			return nil, 0, errRequestListLimit
		}
		if !httpguts.ValidHeaderFieldName(key) {
			return nil, 0, errInvalidRequestHeaders
		}
		name := strings.ToLower(key)
		if name == "user-agent" {
			if userAgent {
				return nil, 0, errInvalidRequestHeaders
			}
			userAgent = true
		}
		for i, value := range values {
			if len(value) > requestListLimit {
				return nil, 0, errRequestListLimit
			}
			if !httpguts.ValidHeaderFieldValue(value) {
				return nil, 0, errInvalidRequestHeaders
			}
			value = textproto.TrimString(value)
			switch name {
			case "host", "content-length", "keep-alive", "proxy-connection":
				continue
			case "connection":
				if i != 0 || value != "" && !strings.EqualFold(value, "keep-alive") && !strings.EqualFold(value, "close") {
					return nil, 0, errInvalidRequestHeaders
				}
				continue
			case "transfer-encoding", "upgrade":
				if i != 0 || value != "" && !strings.EqualFold(value, "chunked") {
					return nil, 0, errInvalidRequestHeaders
				}
				continue
			case "trailer":
				return nil, 0, errInvalidRequestHeaders
			case "te":
				if !strings.EqualFold(value, "trailers") {
					return nil, 0, errInvalidRequestHeaders
				}
				value = "trailers"
			case "accept-encoding":
				// XHTTP carries raw stream data. Never negotiate a decoder.
				if encoding {
					continue
				}
				encoding = true
				value = "identity"
			case "user-agent":
				if i != 0 || value == "" {
					continue
				}
			case "cookie":
				for part := range strings.SplitSeq(value, ";") {
					if part = textproto.TrimString(part); part != "" {
						if err := write(name, part); err != nil {
							return nil, 0, err
						}
					}
				}
				continue
			}
			if err := write(name, value); err != nil {
				return nil, 0, err
			}
		}
	}
	if !userAgent {
		if err := write("user-agent", "Go-http-client/2.0"); err != nil {
			return nil, 0, err
		}
	}
	return out.Bytes(), listBytes, nil
}
