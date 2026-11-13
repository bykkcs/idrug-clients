package provider

import (
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/common/idrugpath"
	C "github.com/metacubex/mihomo/constant"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

func TestAndroidRecoveryDoesNotReusePreviousHealthRound(t *testing.T) {
	idrugpath.Physical.Set(true)
	defer idrugpath.Physical.Set(true)
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { requests.Add(1); w.WriteHeader(204) }))
	defer server.Close()
	proxy, err := adapter.ParseProxy(map[string]any{"name": "test", "type": "direct"})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	hc := NewHealthCheck([]C.Proxy{proxy}, server.URL, 1000, 3600, false, nil)
	defer hc.close()
	hc.check()
	before := requests.Load()
	if before == 0 {
		t.Fatal("initial check not executed")
	}
	idrugpath.Physical.Set(false)
	idrugpath.Physical.Set(true)
	hc.check()
	if requests.Load() == before {
		t.Fatal("recovery reused cached pre-handover health round")
	}
}
