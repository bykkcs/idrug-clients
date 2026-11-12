package dns

import (
	"context"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/idrugpath"
	D "github.com/miekg/dns"
)

type epochDNSClient struct {
	started chan struct{}
	release chan struct{}
	calls atomic.Int32
}

func (c *epochDNSClient) Address() string { return "test:epoch" }
func (c *epochDNSClient) ResetConnection() {}
func (c *epochDNSClient) ExchangeContext(ctx context.Context, query *D.Msg) (*D.Msg, error) {
	n := c.calls.Add(1)
	if n == 1 {
		close(c.started)
		// Deliberately finish an old response even after network cancellation:
		// completed I/O can race the Android handover callback in production.
		<-c.release
	}
	response := new(D.Msg)
	response.SetReply(query)
	response.Answer = []D.RR{&D.A{Hdr: D.RR_Header{Name: query.Question[0].Name,
		Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 60}, A: net.IPv4(192, 0, 2, byte(n))}}
	return response, nil
}

func TestIDrugDNSHandoverDoesNotJoinRetiredFlight(t *testing.T) {
	idrugpath.Physical.Set(true)
	t.Cleanup(func() { idrugpath.Physical.Set(true) })
	client := &epochDNSClient{started: make(chan struct{}), release: make(chan struct{})}
	r := &Resolver{main: []dnsClient{client}, cache: Config{}.newCache()}
	query := new(D.Msg)
	query.SetQuestion("handover.example.", D.TypeA)
	oldDone := make(chan struct{})
	go func() { defer close(oldDone); _, _ = r.ExchangeContext(context.Background(), query.Copy()) }()
	<-client.started
	idrugpath.Physical.Set(false)
	r.ResetConnection()
	r.ClearCache()
	idrugpath.Physical.Set(true)
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	answer, err := r.ExchangeContext(ctx, query.Copy())
	close(client.release)
	<-oldDone
	if err != nil { t.Fatalf("new network query joined retired in-flight DNS request: %v", err) }
	if got := answer.Answer[0].(*D.A).A.String(); got != "192.0.2.2" {
		t.Fatalf("new network received obsolete DNS result: %s", got)
	}
	// The delayed old answer must not overwrite the new network's cache.
	answer, err = r.ExchangeContext(context.Background(), query.Copy())
	if err != nil { t.Fatal(err) }
	if got := answer.Answer[0].(*D.A).A.String(); got != "192.0.2.2" {
		t.Fatalf("retired DNS request repopulated cache: %s", got)
	}
}
