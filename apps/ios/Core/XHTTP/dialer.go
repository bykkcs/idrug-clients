// iDrug Connections, adapted from Xray-core 1b1647cd9ddf (MPL-2.0).
// SPDX-License-Identifier: MPL-2.0

package splithttp

import (
	"context"
	gotls "crypto/tls"
	"fmt"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"runtime"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/apernet/quic-go"
	"github.com/apernet/quic-go/http3"
	"github.com/xtls/xray-core/common"
	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/net/cnc"
	"github.com/xtls/xray-core/common/signal/done"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/browser_dialer"
	"github.com/xtls/xray-core/transport/internet/hysteria/congestion"
	"github.com/xtls/xray-core/transport/internet/hysteria/congestion/bbr"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
	"github.com/xtls/xray-core/transport/internet/stat"
	"github.com/xtls/xray-core/transport/internet/tls"
	"github.com/xtls/xray-core/transport/pipe"
)

type dialerConf struct {
	net.Destination
	*internet.MemoryStreamConfig
}

var (
	globalDialerMap    map[dialerConf]*XmuxManager
	globalDialerAccess sync.Mutex
)

func getHTTPClient(ctx context.Context, dest net.Destination, streamSettings *internet.MemoryStreamConfig) (DialerClient, *XmuxClient) {
	realityConfig := reality.ConfigFromStreamSettings(streamSettings)

	if browser_dialer.HasBrowserDialer() && realityConfig == nil {
		return &BrowserDialerClient{transportConfig: streamSettings.ProtocolSettings.(*Config)}, nil
	}

	globalDialerAccess.Lock()
	defer globalDialerAccess.Unlock()

	if owner := core.FromContext(ctx); owner != nil && !owner.IsRunning() {
		return retiredDialerClient{}, nil
	}
	if globalDialerMap == nil {
		globalDialerMap = make(map[dialerConf]*XmuxManager)
	}

	key := dialerConf{dest, streamSettings}

	xmuxManager, found := globalDialerMap[key]

	if !found {
		transportConfig := streamSettings.ProtocolSettings.(*Config)
		xmuxManager = NewMobileXmuxManager(transportConfig.Xmux, func() XmuxConn {
			return createHTTPClient(dest, streamSettings)
		})
		globalDialerMap[key] = xmuxManager
	}

	xmuxClient := xmuxManager.GetXmuxClient(ctx)
	// Reserve under the pool lock: retirement cannot close a selected client.
	xmuxClient.AddRunning()
	return xmuxClient.XmuxConn.(DialerClient), xmuxClient
}

func decideHTTPVersion(tlsConfig *tls.Config, realityConfig *reality.Config) string {
	if realityConfig != nil {
		return "2"
	}
	if tlsConfig == nil {
		return "1.1"
	}
	if len(tlsConfig.NextProtocol) != 1 {
		return "2"
	}
	if tlsConfig.NextProtocol[0] == "http/1.1" {
		return "1.1"
	}
	if tlsConfig.NextProtocol[0] == "h3" {
		return "3"
	}
	return "2"
}

// A failed setup must release the socket registered with runtimeLifetime,
// including failures before the TLS handshake has started.
func openReality(ctx context.Context, conn net.Conn, cfg *reality.Config, dest net.Destination) (net.Conn, error) {
	secured, err := reality.UClient(conn, cfg, ctx, dest)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	return secured, nil
}

func openQUIC(ctx context.Context, raw net.Conn, tlsCfg *gotls.Config, cfg *quic.Config, params *internet.QuicParams) (*quic.Conn, error) {
	var packet net.PacketConn
	var addr net.Addr
	switch c := raw.(type) {
	case *net.PacketConnWrapper:
		packet, addr = c.PacketConn, c.RemoteAddr()
	case *cnc.Connection:
		packet = &internet.FakePacketConn{Conn: c}
		addr = &net.UDPAddr{IP: []byte{0, 0, 0, 0}}
	default:
		if raw != nil {
			_ = raw.Close()
		}
		return nil, errors.New("XHTTP/3 requires a packet connection")
	}
	if packet == nil {
		return nil, errors.New("missing XHTTP/3 packet connection")
	}
	if addr == nil {
		_ = packet.Close()
		return nil, errors.New("missing XHTTP/3 destination")
	}
	tr := &quic.Transport{Conn: packet, DisableGSO: params.DisableGSO}
	if !params.DisableChromeParrot {
		tr.ConnectionIDGenerator = quic.ZeroLengthConnectionIDGenerator{}
		tlsCfg.GetCertificate = nil
	}
	// The transport owns its listener but not the supplied packet socket.
	// Closing that socket first also wakes readers without deadline support.
	closeTransport := func() {
		_ = packet.Close()
		_ = tr.Close()
	}
	conn, err := tr.DialEarly(ctx, addr, tlsCfg, cfg)
	if err != nil {
		closeTransport()
		return nil, err
	}
	context.AfterFunc(conn.Context(), closeTransport)
	switch params.Congestion {
	case "", "bbr":
		congestion.UseBBR(conn, bbr.Profile(params.BbrProfile))
	case "force-brutal":
		congestion.UseBrutal(conn, params.BrutalUp, params.BrutalDisableLossCompensation)
	}
	return conn, nil
}

func createHTTPClient(dest net.Destination, streamSettings *internet.MemoryStreamConfig) DialerClient {
	tlsConfig := tls.ConfigFromStreamSettings(streamSettings)
	realityConfig := reality.ConfigFromStreamSettings(streamSettings)
	lifetime := newRuntimeLifetime()

	httpVersion := decideHTTPVersion(tlsConfig, realityConfig)
	if httpVersion == "3" {
		dest.Network = net.Network_UDP // better to keep this line
	}

	var gotlsConfig *gotls.Config

	if tlsConfig != nil {
		gotlsConfig = tlsConfig.GetTLSConfig(tls.WithDestination(dest))
	}

	transportConfig := streamSettings.ProtocolSettings.(*Config)

	dialContext := func(ctxInner context.Context) (net.Conn, error) {
		var conn net.Conn
		var err error
		if streamSettings.FinalMask != nil {
			conn, err = dialCustomWithLifetime(lifetime, ctxInner, dest, func(ctx context.Context) (net.Conn, error) { return streamSettings.FinalMask.DialTCP(ctx, dest) })
		} else {
			conn, err = dialWithLifetime(lifetime, ctxInner, dest, streamSettings.SocketSettings)
		}
		if err != nil {
			return nil, err
		}

		if realityConfig != nil {
			return openReality(ctxInner, conn, realityConfig, dest)
		}

		if gotlsConfig != nil {
			if fingerprint := tls.GetFingerprint(tlsConfig.Fingerprint); fingerprint != nil {
				conn = tls.UClient(conn, gotlsConfig, fingerprint)
				if err := conn.(*tls.UConn).HandshakeContext(ctxInner); err != nil {
					_ = conn.Close()
					return nil, err
				}
			} else {
				conn = tls.Client(conn, gotlsConfig)
			}
		}

		return conn, nil
	}

	var keepAlivePeriod time.Duration
	if streamSettings.ProtocolSettings.(*Config).Xmux != nil {
		keepAlivePeriod = time.Duration(streamSettings.ProtocolSettings.(*Config).Xmux.HKeepAlivePeriod) * time.Second
	}

	var transport http.RoundTripper

	if httpVersion == "3" {
		quicParams := streamSettings.QuicParams
		if quicParams == nil {
			quicParams = &internet.QuicParams{
				BbrProfile: string(bbr.ProfileStandard),
			}
		}

		quicConfig := &quic.Config{
			InitialStreamReceiveWindow:     quicParams.InitStreamReceiveWindow,
			MaxStreamReceiveWindow:         quicParams.MaxStreamReceiveWindow,
			InitialConnectionReceiveWindow: quicParams.InitConnReceiveWindow,
			MaxConnectionReceiveWindow:     quicParams.MaxConnReceiveWindow,
			MaxIdleTimeout:                 time.Duration(quicParams.MaxIdleTimeout) * time.Second,
			KeepAlivePeriod:                time.Duration(quicParams.KeepAlivePeriod) * time.Second,
			MaxIncomingStreams:             quicParams.MaxIncomingStreams,
			DisablePathMTUDiscovery:        quicParams.DisablePathMtuDiscovery || (runtime.GOOS != "linux" && runtime.GOOS != "windows" && runtime.GOOS != "darwin"),
			ChromeParrot:                   !quicParams.DisableChromeParrot,
		}
		if quicParams.MaxIdleTimeout == 0 {
			quicConfig.MaxIdleTimeout = net.ConnIdleTimeout
		}
		if quicParams.KeepAlivePeriod == 0 {
			if keepAlivePeriod == 0 {
				quicConfig.KeepAlivePeriod = net.QuicgoH3KeepAlivePeriod
			} else if keepAlivePeriod > 0 {
				quicConfig.KeepAlivePeriod = keepAlivePeriod
			}
		}
		if quicParams.MaxIncomingStreams == 0 {
			// these two are defaults of quic-go/http3. the default of quic-go (no
			// http3) is different, so it is hardcoded here for clarity.
			// https://github.com/quic-go/quic-go/blob/b8ea5c798155950fb5bbfdd06cad1939c9355878/http3/client.go#L36-L39
			quicConfig.MaxIncomingStreams = -1
		}

		transport = &http3.Transport{
			QUICConfig:      quicConfig,
			TLSClientConfig: gotlsConfig,
			Dial: func(ctx context.Context, addr string, tlsCfg *gotls.Config, cfg *quic.Config) (*quic.Conn, error) {
				var conn net.Conn
				var err error
				if streamSettings.FinalMask != nil {
					conn, err = dialCustomWithLifetime(lifetime, ctx, dest, func(ctx context.Context) (net.Conn, error) { return streamSettings.FinalMask.DialUDP(ctx, dest) })
				} else {
					conn, err = dialWithLifetime(lifetime, ctx, dest, streamSettings.SocketSettings)
				}
				if err != nil {
					return nil, errors.New("failed to dial to dest").Base(err)
				}
				return openQUIC(ctx, conn, tlsCfg, cfg, quicParams)
			},
		}
	} else if httpVersion == "2" {
		// Disable idle HTTP/2 PING wakeups on mobile (WriteByteTimeout + NWPathMonitor detect dead paths).
		pingInterval := time.Duration(0)
		if keepAlivePeriod > 0 {
			pingInterval = max(keepAlivePeriod, 120*time.Second)
		}
		var h2Only http.Protocols
		h2Only.SetHTTP2(true)
		transport = &http.Transport{
			DialTLSContext: func(ctxInner context.Context, network string, addr string) (net.Conn, error) {
				c, err := dialContext(ctxInner)
				if err != nil {
					return nil, err
				}
				return mobileH2Conn{Conn: c}, nil
			},
			Protocols:           &h2Only,
			MaxIdleConns:        2,
			MaxIdleConnsPerHost: 2,
			MaxConnsPerHost:     3,
			IdleConnTimeout:     60 * time.Second,
			HTTP2: &http.HTTP2Config{
				MaxReadFrameSize:              16 << 10,
				MaxReceiveBufferPerConnection: 256 << 10,
				MaxReceiveBufferPerStream:     64 << 10,
				MaxDecoderHeaderTableSize:     4096,
				MaxEncoderHeaderTableSize:     4096,
				SendPingTimeout:               pingInterval,
				PingTimeout:                   10 * time.Second,
				WriteByteTimeout:              20 * time.Second,
			},
		}
	} else {
		httpDialContext := func(ctxInner context.Context, network string, addr string) (net.Conn, error) {
			return dialContext(ctxInner)
		}

		transport = &http.Transport{
			DialTLSContext:  httpDialContext,
			DialContext:     httpDialContext,
			IdleConnTimeout: net.ConnIdleTimeout,
			// chunked transfer download with KeepAlives is buggy with
			// http.Client and our custom dial context.
			DisableKeepAlives: true,
		}
	}

	client := &DefaultDialerClient{
		lifetime:        lifetime,
		cancelLifetime:  lifetime.Close,
		transportConfig: transportConfig,
		client: &http.Client{
			Transport: transport,
		},
		httpVersion:    httpVersion,
		dialUploadConn: dialContext,
	}

	trackRuntimeClient(client)
	return client
}

func init() {
	common.Must(internet.RegisterTransportDialer(protocolName, Dial))
}

type xhttpEndpoint struct {
	dest     net.Destination
	settings *internet.MemoryStreamConfig
	config   *Config
	version  string
	target   url.URL
}

func prepareEndpoint(dest net.Destination, settings *internet.MemoryStreamConfig) (xhttpEndpoint, error) {
	if settings == nil || dest.Address == nil {
		return xhttpEndpoint{}, errors.New("missing XHTTP endpoint")
	}
	transportConfiguration, ok := settings.ProtocolSettings.(*Config)
	if !ok || transportConfiguration == nil {
		return xhttpEndpoint{}, errors.New("invalid XHTTP transport settings")
	}
	tlsConfig := tls.ConfigFromStreamSettings(settings)
	realityConfig := reality.ConfigFromStreamSettings(settings)
	httpVersion := decideHTTPVersion(tlsConfig, realityConfig)
	if httpVersion == "3" {
		dest.Network = net.Network_UDP
		if params := settings.QuicParams; params != nil {
			switch params.Congestion {
			case "", "bbr", "reno", "force-brutal":
			default:
				return xhttpEndpoint{}, errors.New("unsupported XHTTP/3 congestion control")
			}
		}
	}

	var requestURL url.URL

	if tlsConfig != nil || realityConfig != nil {
		requestURL.Scheme = "https"
	} else {
		requestURL.Scheme = "http"
	}
	requestURL.Host = transportConfiguration.Host
	if requestURL.Host == "" && tlsConfig != nil {
		requestURL.Host = tlsConfig.ServerName
	}
	if requestURL.Host == "" && realityConfig != nil {
		requestURL.Host = realityConfig.ServerName
	}
	if requestURL.Host == "" {
		requestURL.Host = dest.Address.String()
	}
	if browser_dialer.HasBrowserDialer() && realityConfig == nil {
		// For Browser Dialer's optimized IP and non-standard port
		if !(requestURL.Scheme == "http" && dest.Port == 80) && !(requestURL.Scheme == "https" && dest.Port == 443) {
			requestURL.Host += ":" + dest.Port.String()
		}
	}

	requestURL.Path = transportConfiguration.GetNormalizedPath()
	requestURL.RawQuery = transportConfiguration.GetNormalizedQuery()

	return xhttpEndpoint{dest: dest, settings: settings, config: transportConfiguration, version: httpVersion, target: requestURL}, nil
}

// Validate and publish the cached download endpoint before either XMUX
// reservation. Concurrent dials must use the same settings pointer as pool key.
func prepareDownload(parent *internet.MemoryStreamConfig, raw *internet.StreamConfig) (xhttpEndpoint, error) {
	globalDialerAccess.Lock()
	defer globalDialerAccess.Unlock()
	settings := parent.DownloadSettings
	if settings == nil {
		if raw.Address == nil || raw.Address.Address == nil {
			return xhttpEndpoint{}, errors.New("missing XHTTP download address")
		}
		var err error
		settings, err = internet.ToMemoryStreamConfig(raw)
		if err != nil {
			return xhttpEndpoint{}, errors.New("invalid XHTTP download settings").Base(err)
		}
		if parent.SocketSettings != nil && parent.SocketSettings.Penetrate {
			settings.SocketSettings = parent.SocketSettings
		}
	}
	if settings.Destination == nil {
		return xhttpEndpoint{}, errors.New("missing XHTTP download destination")
	}
	endpoint, err := prepareEndpoint(*settings.Destination, settings)
	if err != nil {
		return xhttpEndpoint{}, err
	}
	if parent.DownloadSettings == nil {
		parent.DownloadSettings = settings
	}
	return endpoint, nil
}

func Dial(ctx context.Context, dest net.Destination, streamSettings *internet.MemoryStreamConfig) (stat.Connection, error) {
	up, err := prepareEndpoint(dest, streamSettings)
	if err != nil {
		return nil, err
	}
	dest, requestURL, transportConfiguration := up.dest, up.target, up.config
	mode := transportConfiguration.Mode
	if mode == "" || mode == "auto" {
		mode = "packet-up"
		if reality.ConfigFromStreamSettings(streamSettings) != nil {
			mode = "stream-one"
			if transportConfiguration.DownloadSettings != nil {
				mode = "stream-up"
			}
		}
	}
	var maxUploadSize int32
	if mode != "stream-one" && mode != "stream-up" {
		size := transportConfiguration.GetNormalizedScMaxEachPostBytes()
		if size.From <= 0 || size.To < size.From {
			return nil, errors.New("invalid XHTTP scMaxEachPostBytes")
		}
		maxUploadSize = size.rand()
	}
	down := up
	if raw := transportConfiguration.DownloadSettings; raw != nil {
		down, err = prepareDownload(streamSettings, raw)
		if err != nil {
			return nil, err
		}
	}

	sessionId := ""
	if mode != "stream-one" {
		sessionId = transportConfiguration.GenerateSessionID()
	}

	errors.LogInfo(ctx, fmt.Sprintf("XHTTP is dialing to %s, mode %s, HTTP version %s, host %s", dest, mode, up.version, requestURL.Host))
	httpClient, xmuxClient := getHTTPClient(ctx, dest, streamSettings)
	requestURL2 := down.target
	httpClient2, xmuxClient2 := httpClient, xmuxClient
	if transportConfiguration.DownloadSettings != nil {
		httpClient2, xmuxClient2 = getHTTPClient(ctx, down.dest, down.settings)
		errors.LogInfo(ctx, fmt.Sprintf("XHTTP is downloading from %s, mode stream-down, HTTP version %s, host %s", down.dest, down.version, requestURL2.Host))
	}

	var posts *mobilePostDrain

	conn := splitConn{
		onClose: func() {
			if posts != nil {
				posts.finish(false)
			} else if xmuxClient != nil {
				xmuxClient.DoneRunning()
			}
			if xmuxClient2 != nil && transportConfiguration.DownloadSettings != nil {
				xmuxClient2.DoneRunning()
			}
		},
	}

	if mode == "stream-one" {
		if xmuxClient != nil {
			xmuxClient.LeftRequests.Add(-1)
		}
		if err := conn.open(ctx, httpClient, requestURL.String(), sessionId, streamh2.Duplex); err != nil {
			conn.Close()
			return nil, err
		}
		return &conn, nil
	}
	if xmuxClient2 != nil {
		xmuxClient2.LeftRequests.Add(-1)
	}
	if mode == "stream-up" {
		if err := conn.open(ctx, httpClient2, requestURL2.String(), sessionId, streamh2.Download); err != nil {
			conn.Close()
			return nil, err
		}
		if xmuxClient != nil {
			xmuxClient.LeftRequests.Add(-1)
		}
		if err := conn.open(ctx, httpClient, requestURL.String(), sessionId, streamh2.Upload); err != nil {
			conn.Close()
			return nil, err
		}
		return &conn, nil
	}
	// Packet-up retains its own HTTP request/response transport and pacing.
	conn.reader, conn.remoteAddr, conn.localAddr, err = httpClient2.OpenStream(ctx, requestURL2.String(), sessionId, nil, false)
	if err != nil {
		conn.Close()
		return nil, err
	}

	scMinPostsIntervalMs := transportConfiguration.GetNormalizedScMinPostsIntervalMs()
	// The first buffer may exceed the pipe limit. Reserve space for it.
	uploadPipeReader, uploadPipeWriter := pipe.New(pipe.WithSizeLimit(max(0, maxUploadSize-buf.Size)))

	conn.writer = uploadWriter{
		uploadPipeWriter,
		maxUploadSize,
	}

	posts = newMobilePostDrain(xmuxClient)
	go func() {
		defer posts.finish(true)
		ctx := context.WithValue(ctx, mobilePostKey{}, posts)
		var seq int64
		var lastWrite time.Time

		dynamicHTTPClient := httpClient
		dynamicXmuxClient := xmuxClient
		ownsDynamicLease := false
		defer func() {
			if ownsDynamicLease && dynamicXmuxClient != nil {
				dynamicXmuxClient.DoneRunning()
			}
		}()
		for {
			// by offloading the uploads into a buffered pipe, multiple conn.Write
			// calls get automatically batched together into larger POST requests.
			// without batching, bandwidth is extremely limited.
			remainder, err := uploadPipeReader.ReadMultiBuffer()
			if err != nil {
				break
			}

			doSplit := atomic.Bool{}
			for doSplit.Store(true); doSplit.Load(); {
				var chunk buf.MultiBuffer
				remainder, chunk = buf.SplitSize(remainder, maxUploadSize)
				if chunk.IsEmpty() {
					break
				}

				wroteRequest := done.New()

				ctx := httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
					WroteRequest: func(httptrace.WroteRequestInfo) {
						wroteRequest.Close()
					},
				})

				seqStr := strconv.FormatInt(seq, 10)
				seq += 1

				var delay time.Duration
				if scMinPostsIntervalMs.From > 0 {
					delay = time.Duration(scMinPostsIntervalMs.rand())*time.Millisecond - time.Since(lastWrite)
				}
				if !posts.wait(delay) {
					buf.ReleaseMulti(chunk)
					buf.ReleaseMulti(remainder)
					uploadPipeReader.Interrupt()
					return
				}

				lastWrite = time.Now()

				if dynamicXmuxClient != nil && (dynamicXmuxClient.LeftRequests.Add(-1) <= 0 ||
					(dynamicXmuxClient.UnreusableAt != time.Time{} && lastWrite.After(dynamicXmuxClient.UnreusableAt))) {
					previousLease := dynamicXmuxClient
					dynamicHTTPClient, dynamicXmuxClient = getHTTPClient(ctx, dest, streamSettings)
					if ownsDynamicLease && previousLease != nil {
						previousLease.DoneRunning()
					}
					ownsDynamicLease = true
				}

				// A POST can outlive the loop's next pool rotation. Keep its
				// transport until the response/error, not just WroteRequest.
				if dynamicXmuxClient != nil {
					dynamicXmuxClient.AddRunning()
				}
				go func(hClient DialerClient, lease *XmuxClient) {
					if lease != nil {
						defer lease.DoneRunning()
					}
					err := hClient.PostPacket(
						ctx,
						requestURL.String(),
						sessionId,
						seqStr,
						chunk,
					)
					wroteRequest.Close()
					if err != nil {
						if !posts.timedOut() {
							errors.LogInfoInner(ctx, err, "failed to send upload")
						}
						uploadPipeReader.Interrupt()
						doSplit.Store(false)
					}
				}(dynamicHTTPClient, dynamicXmuxClient)

				if _, ok := dynamicHTTPClient.(*DefaultDialerClient); ok {
					<-wroteRequest.Wait()
				}
			}
			buf.ReleaseMulti(remainder)
		}
	}()

	return stat.Connection(&conn), nil
}

// A wrapper around pipe that ensures the size limit is exactly honored.
//
// The MultiBuffer pipe accepts any single WriteMultiBuffer call even if that
// single MultiBuffer exceeds the size limit, and then starts blocking on the
// next WriteMultiBuffer call. This means that ReadMultiBuffer can return more
// bytes than the size limit. We work around this by splitting a potentially
// too large write up into multiple.
type uploadWriter struct {
	*pipe.Writer
	maxLen int32
}

func (w uploadWriter) Write(b []byte) (int, error) {
	return w.writeMobileUpload(b)
}
