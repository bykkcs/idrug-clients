package splithttp

import (
	"context"
	"errors"
	"io"
	"net"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/signal/done"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/transport/internet"
	tlsconfig "github.com/xtls/xray-core/transport/internet/tls"
)

func TestIDrugRuntimeCloseStopsXHTTPPoolAndCachedClient(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dest := xnet.TCPDestination(xnet.LocalHostIP, xnet.Port(listener.Addr().(*net.TCPAddr).Port))
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	client := createHTTPClient(dest, settings).(*DefaultDialerClient)
	requestContext := client.requestContext(context.Background())
	conn, err := client.dialUploadConn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	remote, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer remote.Close()
	globalDialerMap = map[dialerConf]*XmuxManager{{Destination: dest, MemoryStreamConfig: settings}: {xmuxClients: []*XmuxClient{{XmuxConn: client}}}}
	CloseRuntimeDialers()
	if len(globalDialerMap) != 0 || !client.IsClosed() {
		t.Fatal("retired XHTTP pool/client retained")
	}
	if requestContext.Err() != context.Canceled {
		t.Fatal("detached request outlived runtime")
	}
	_ = remote.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := remote.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("old TCP socket remains open: %v", err)
	}
	if conn, err := client.dialUploadConn(context.Background()); err == nil {
		conn.Close()
		t.Fatal("retired client dialed again")
	}
	CloseRuntimeDialers()
	retired := context.WithValue(context.Background(), core.XrayKey(1), &core.Instance{})
	dead, _ := getHTTPClient(retired, dest, settings)
	if !dead.IsClosed() || len(globalDialerMap) != 0 {
		t.Fatal("retired core repopulated XHTTP pool")
	}
}

// XMUX removes a client from its reusable list before its last live stream
// finishes. Runtime retirement must still own this draining client.
func TestIDrugRuntimeCloseRetiresDrainingXMUXClient(t *testing.T) {
	CloseRuntimeDialers()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dest := xnet.TCPDestination(xnet.LocalHostIP, xnet.Port(listener.Addr().(*net.TCPAddr).Port))
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	dialer, xmux := getHTTPClient(context.Background(), dest, settings)
	old := dialer.(*DefaultDialerClient)
	defer old.Close()
	defer xmux.DoneRunning()
	conn, err := old.dialUploadConn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	peer, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()

	globalDialerAccess.Lock()
	xmux.leftUsage = 0
	globalDialerAccess.Unlock()
	replacement, replacementLease := getHTTPClient(context.Background(), dest, settings)
	defer replacementLease.DoneRunning()
	defer replacement.(*DefaultDialerClient).Close()
	if replacement == old || old.IsClosed() || !xmux.NotUsed.Load() {
		t.Fatal("test failed to establish a draining active XMUX client")
	}
	CloseRuntimeDialers()
	if !old.IsClosed() || old.requestContext(context.Background()).Err() != context.Canceled {
		t.Fatal("draining XMUX client outlived retired runtime and retained the old physical path")
	}
	_ = peer.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := peer.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("draining XMUX physical socket remains open: %v", err)
	}
}

func TestIDrugRuntimeCloseWaitsForInFlightSocketSetup(t *testing.T) {
	previous := internet.Controllers
	t.Cleanup(func() { internet.Controllers = previous })
	entered := make(chan struct{})
	release := make(chan struct{})
	internet.Controllers = []func(string, string, syscall.RawConn) error{func(_, _ string, _ syscall.RawConn) error {
		close(entered)
		<-release
		return nil
	}}
	lifetime := newRuntimeLifetime()
	dialDone := make(chan error, 1)
	go func() {
		c, err := dialWithLifetime(lifetime, context.Background(), xnet.TCPDestination(xnet.LocalHostIP, 9), nil)
		if c != nil {
			c.Close()
		}
		dialDone <- err
	}()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("dial did not reach controller")
	}
	closed := make(chan struct{})
	go func() { lifetime.Close(); close(closed) }()
	<-lifetime.Done()
	select {
	case <-closed:
		t.Fatal("close returned before old socket setup finished")
	default:
	}
	close(release)
	select {
	case err := <-dialDone:
		if err == nil {
			t.Fatal("cancelled dial succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("cancelled dial stuck")
	}
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("runtime close stuck")
	}
	if c, err := dialWithLifetime(lifetime, context.Background(), xnet.TCPDestination(xnet.LocalHostIP, 9), nil); err == nil {
		c.Close()
		t.Fatal("retired lifetime accepted dial")
	}
}

func TestIDrugRuntimeCloseClosesHTTP3UDPSocket(t *testing.T) {
	lifetime := newRuntimeLifetime()
	conn, err := dialWithLifetime(lifetime, context.Background(), xnet.UDPDestination(xnet.LocalHostIP, 9), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := conn.(*xnet.PacketConnWrapper); !ok {
		t.Fatal("UDP wrapper type changed; QUIC could not use it")
	}
	packet := conn.(*xnet.PacketConnWrapper).PacketConn
	if _, ok := packet.(interface {
		SyscallConn() (syscall.RawConn, error)
		SetReadBuffer(int) error
		ReadMsgUDP([]byte, []byte) (int, int, int, *net.UDPAddr, error)
		WriteMsgUDP([]byte, []byte, *net.UDPAddr) (int, int, error)
	}); !ok {
		t.Fatal("UDP OOB/socket capabilities were lost")
	}
	lifetime.Close()
	if _, err := conn.Write([]byte("retired")); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("retired UDP socket still usable: %v", err)
	}
}

type countedReadCloser struct{ closed atomic.Int32 }

func (*countedReadCloser) Read([]byte) (int, error) { return 0, io.EOF }
func (c *countedReadCloser) Close() error           { c.closed.Add(1); return nil }

func TestIDrugWaitReadCloserRetiresLateResponse(t *testing.T) {
	for i := 0; i < 100; i++ {
		w := &WaitReadCloser{wait: done.New()}
		rc := &countedReadCloser{}
		read := make(chan error, 1)
		go func() { _, err := w.Read(make([]byte, 1)); read <- err }()
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
		w.Set(rc)
		if err := <-read; !errors.Is(err, io.ErrClosedPipe) {
			t.Fatal(err)
		}
		w.Close()
		if rc.closed.Load() != 1 {
			t.Fatal("late response body not closed exactly once")
		}
	}
}

// Real HTTP/2 requests through the configured custom TLS dialer must not fan
// out one physical handshake per stream while the first ClientHello is stuck.
func TestIDrugXHTTPBoundsPendingTLSHandshakes(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan net.Conn, 32)
	go func() {
		for {
			peer, e := listener.Accept()
			if e != nil {
				return
			}
			accepted <- peer
		}
	}()
	dest := xnet.TCPDestination(xnet.LocalHostIP, xnet.Port(listener.Addr().(*net.TCPAddr).Port))
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}, SecurityType: "xray.transport.internet.tls.Config",
		SecuritySettings: &tlsconfig.Config{ServerName: "stalled.idrug.test", NextProtocol: []string{"h2"}, Fingerprint: "chrome"}}
	client := createHTTPClient(dest, settings).(*DefaultDialerClient)
	defer func() {
		client.Close()
		for {
			select {
			case peer := <-accepted:
				peer.Close()
			default:
				return
			}
		}
	}()
	done := make(chan struct{}, 16)
	for i := 0; i < 16; i++ {
		go func() {
			body, _, _, _ := client.OpenStream(context.Background(), "https://stalled.idrug.test/", "", nil, false)
			if body != nil {
				body.Close()
			}
			done <- struct{}{}
		}()
	}
	var first net.Conn
	select {
	case first = <-accepted:
	case <-time.After(time.Second):
		t.Fatal("TLS dial never started")
	}
	defer first.Close()
	select {
	case extra := <-accepted:
		extra.Close()
		t.Fatal("one XHTTP client started multiple physical TLS handshakes while its first handshake was stalled")
	case <-time.After(200 * time.Millisecond):
	}
	client.Close()
	for i := 0; i < 16; i++ {
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("retired queued XHTTP dial did not exit")
		}
	}
}

// Selection reserves a stream before releasing the pool mutex. Otherwise an
// idle-exit retirement can close a client while Dial still prepares its URL.
func TestIDrugXHTTPSelectionReservesBeforeRetirement(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	dest := xnet.TCPDestination(xnet.LocalHostIP, 9)
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	_, lease := getHTTPClient(context.Background(), dest, settings)
	if got := lease.Running.Load(); got != 1 {
		t.Fatalf("client escaped pool without a stream reservation: Running=%d", got)
	}
	lease.DoneRunning()
}

func TestIDrugDozeRetirementDrainsActiveXHTTP(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dest := xnet.TCPDestination(xnet.LocalHostIP, xnet.Port(listener.Addr().(*net.TCPAddr).Port))
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	dialer, lease := getHTTPClient(context.Background(), dest, settings)
	old := dialer.(*DefaultDialerClient)
	socket, err := old.dialUploadConn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	peer, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	if got := RetireRuntimeDialers(); got != 1 {
		t.Fatalf("retired=%d", got)
	}
	if old.IsClosed() {
		t.Fatal("Doze exit killed an active stream")
	}
	replacement, nextLease := getHTTPClient(context.Background(), dest, settings)
	defer nextLease.DoneRunning()
	if replacement == old {
		t.Fatal("new request reused the pre-Doze transport")
	}
	_ = socket.SetWriteDeadline(time.Now().Add(time.Second))
	if _, err := socket.Write([]byte{42}); err != nil {
		t.Fatal(err)
	}
	_ = peer.SetReadDeadline(time.Now().Add(time.Second))
	b := make([]byte, 1)
	if _, err := io.ReadFull(peer, b); err != nil || b[0] != 42 {
		t.Fatalf("active stream failed: %v", err)
	}
	lease.DoneRunning()
	if !old.IsClosed() {
		t.Fatal("last stream did not close retired transport")
	}
	if _, err := peer.Read(b); !errors.Is(err, io.EOF) {
		t.Fatalf("retired TCP socket retained: %v", err)
	}

}

func TestIDrugDozeRetirementClosesIdleAndDoesNotPoll(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	client, lease := getHTTPClient(context.Background(), xnet.TCPDestination(xnet.LocalHostIP, 9), settings)
	lease.DoneRunning()
	if RetireRuntimeDialers() != 1 || !client.IsClosed() {
		t.Fatal("idle client was retained")
	}
	if RetireRuntimeDialers() != 0 {
		t.Fatal("duplicate idle exit created work")
	}
	runtimeClients.Lock()
	count := len(runtimeClients.clients)
	runtimeClients.Unlock()
	if count != 0 {
		t.Fatalf("runtime registry leaked %d clients", count)
	}
}
