package splithttp

import (
	"context"
	"io"
	stdnet "net"
	"net/http"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	xerrors "github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

func TestMobileStreamUpCloseReleasesBothRequests(t *testing.T) {
	xerrors.LogInfo(t.Context(), "testing stream-up lifetime over net.Pipe")
	synctest.Test(t, func(t *testing.T) {
		dest := net.TCPDestination(net.LocalHostIP, 443)
		cfg := &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{
			Mode: "stream-up", Host: "local.invalid",
		}}
		var active atomic.Int32
		body := make(chan byte, 1)
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			active.Add(1)
			defer active.Add(-1)
			if r.Method == "GET" {
				w.(http.Flusher).Flush()
			} else {
				var b [1]byte
				if _, err := io.ReadFull(r.Body, b[:]); err != nil {
					t.Error(err)
					return
				}
				body <- b[0]
				// Never respond to the streaming upload, even after EOF.
			}
			<-r.Context().Done()
		})
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			c := createHTTPClient(dest, cfg).(*DefaultDialerClient)
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (stdnet.Conn, error) {
				local, peer := stdnet.Pipe()
				go (&http2.Server{}).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
				return mobileH2Conn{Conn: local}, nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{dest, cfg}: manager}
		defer CloseRuntimeDialers()
		lease := manager.newXmuxClient()
		conn, err := Dial(t.Context(), dest, cfg)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Write([]byte{7}); err != nil {
			t.Fatal(err)
		}
		if <-body != 7 {
			t.Fatal("wrong payload")
		}
		synctest.Wait()
		if active.Load() != 2 {
			t.Fatalf("requests before close = %d", active.Load())
		}
		conn.Close()
		time.Sleep(90 * time.Second)
		synctest.Wait()
		if active.Load() != 0 || lease.Running.Load() != 0 || lease.XmuxConn.IsClosed() {
			t.Fatalf("after close active=%d leases=%d retired=%v", active.Load(), lease.Running.Load(), lease.XmuxConn.IsClosed())
		}
	})
}
