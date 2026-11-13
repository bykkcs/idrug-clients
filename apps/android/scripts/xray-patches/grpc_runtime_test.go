package grpc

import (
	"context"
	"github.com/xtls/xray-core/transport/internet/grpc/encoding"
	"io"
	stdnet "net"
	"syscall"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/transport/internet"
	grpcapi "google.golang.org/grpc"
	"google.golang.org/grpc/connectivity"
	"google.golang.org/grpc/credentials/insecure"
)

func TestIDrugRuntimeCloseShutsDownGRPCAndClearsPool(t *testing.T) {
	client, err := grpcapi.NewClient("passthrough:///127.0.0.1:9", grpcapi.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}
	globalDialerMap = map[dialerConf]*grpcapi.ClientConn{{Destination: net.TCPDestination(net.LocalHostIP, 9), MemoryStreamConfig: settings}: client}
	CloseRuntimeDialers()
	if client.GetState() != connectivity.Shutdown {
		t.Fatal("old grpc client remains active")
	}
	if len(globalDialerMap) != 0 {
		t.Fatal("old grpc pool retained")
	}
	CloseRuntimeDialers()
	retired := context.WithValue(context.Background(), core.XrayKey(1), &core.Instance{})
	if _, err := getGrpcClient(retired, net.TCPDestination(net.LocalHostIP, 9), settings); err == nil {
		t.Fatal("retired core recreated grpc client")
	}
	if len(globalDialerMap) != 0 {
		t.Fatal("retired core repopulated pool")
	}
}

func TestIDrugRuntimeCloseJoinsGRPCCustomDial(t *testing.T) {
	previous := internet.Controllers
	t.Cleanup(func() { internet.Controllers = previous })
	entered, release := make(chan struct{}), make(chan struct{})
	internet.Controllers = []func(string, string, syscall.RawConn) error{func(_, _ string, _ syscall.RawConn) error {
		close(entered)
		<-release
		return nil
	}}
	client, err := getGrpcClient(context.Background(), net.TCPDestination(net.LocalHostIP, 9), &internet.MemoryStreamConfig{ProtocolSettings: &Config{}})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("grpc did not dial")
	}
	closed := make(chan struct{})
	go func() { CloseRuntimeDialers(); close(closed) }()
	deadline := time.Now().Add(time.Second)
	for client.GetState() != connectivity.Shutdown && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if client.GetState() != connectivity.Shutdown {
		t.Fatal("grpc did not shut down")
	}
	select {
	case <-closed:
		t.Fatal("close returned while old grpc socket callback was active")
	default:
	}
	close(release)
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("grpc close did not join cancelled dial")
	}
}

type heldGRPCServer struct {
	encoding.UnimplementedGRPCServiceServer
	started   chan struct{}
	cancelled chan struct{}
}

func (s *heldGRPCServer) Tun(stream encoding.GRPCService_TunServer) error {
	close(s.started)
	<-stream.Context().Done()
	close(s.cancelled)
	return nil
}

func TestIDrugGRPCLogicalCloseCancelsServerStream(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	listener, err := stdnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	server := grpcapi.NewServer()
	defer server.Stop()
	held := &heldGRPCServer{started: make(chan struct{}), cancelled: make(chan struct{})}
	encoding.RegisterGRPCServiceServerX(server, held, "idrug-test", "Tun", "TunMulti")
	go server.Serve(listener)
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{ServiceName: "idrug-test"}}
	conn, err := dialgRPC(context.Background(), net.TCPDestination(net.LocalHostIP, net.Port(listener.Addr().(*stdnet.TCPAddr).Port)), settings)
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-held.started:
	case <-time.After(time.Second):
		t.Fatal("stream did not start")
	}
	conn.Close()
	select {
	case <-held.cancelled:
	case <-time.After(200 * time.Millisecond):
		t.Fatal("logical Close left HTTP/2 stream and server request alive")
	}
}

type echoGRPCServer struct {
	encoding.UnimplementedGRPCServiceServer
}

func (echoGRPCServer) Tun(stream encoding.GRPCService_TunServer) error {
	for {
		message, err := stream.Recv()
		if err != nil {
			return err
		}
		if err := stream.Send(message); err != nil {
			return err
		}
	}
}

func TestIDrugGRPCDozeRetirementPreservesTraffic(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	listener, err := stdnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	server := grpcapi.NewServer()
	defer server.Stop()
	encoding.RegisterGRPCServiceServerX(server, echoGRPCServer{}, "idrug-echo", "Tun", "TunMulti")
	go server.Serve(listener)
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{ServiceName: "idrug-echo"}}
	dest := net.TCPDestination(net.LocalHostIP, net.Port(listener.Addr().(*stdnet.TCPAddr).Port))
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	first, err := dialgRPC(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	globalDialerAccess.Lock()
	old := globalDialerMap[dialerConf{dest, settings}]
	globalDialerAccess.Unlock()
	if RetireRuntimeDialers() != 1 {
		t.Fatal("pool not retired")
	}
	if old.GetState() == connectivity.Shutdown {
		t.Fatal("idle exit terminated active RPC")
	}
	second, err := dialgRPC(ctx, dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	globalDialerAccess.Lock()
	replacement := globalDialerMap[dialerConf{dest, settings}]
	globalDialerAccess.Unlock()
	if replacement == old {
		t.Fatal("new RPC reused pre-idle HTTP/2 client")
	}
	for _, conn := range []net.Conn{first, second} {
		if _, err := conn.Write([]byte("data")); err != nil {
			t.Fatal(err)
		}
		b := make([]byte, 4)
		if _, err := io.ReadFull(conn, b); err != nil || string(b) != "data" {
			t.Fatalf("traffic=%q error=%v", b, err)
		}
	}
	first.Close()
	if old.GetState() != connectivity.Shutdown {
		t.Fatal("drained RPC retained physical client")
	}
	if replacement.GetState() == connectivity.Shutdown {
		t.Fatal("old stream Close shut down replacement")
	}
	second.Close()
	RetireRuntimeDialers()
	globalDialerAccess.Lock()
	retained := len(runtimeDialers)
	globalDialerAccess.Unlock()
	if retained != 0 {
		t.Fatalf("retired gRPC registry retained %d clients", retained)
	}
}
