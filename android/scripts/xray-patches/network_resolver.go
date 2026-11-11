package dns

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"strings"

	wire "github.com/miekg/dns"
)

// Android owns DNS64, private DNS and resolver failover for its selected Network.
// Expose its complete address set to Go's dialer, without binding a local port
// or performing another physical DNS query through Go's default resolver.
// The limit spans core generations: cancellation cannot interrupt a JNI call.
var networkLookups = make(chan struct{}, 4)

func newNetworkResolver(lookup func(string) string) *net.Resolver {
	return &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			client, server := net.Pipe()
			// net.Pipe is a stream, so net.Resolver uses DNS-over-TCP framing,
			// even when it originally requested a UDP transport.
			go func() {
				defer server.Close()
				stop := context.AfterFunc(ctx, func() { server.Close() })
				defer stop()
				var size [2]byte
				if _, err := io.ReadFull(server, size[:]); err != nil {
					return
				}
				request := make([]byte, binary.BigEndian.Uint16(size[:]))
				if _, err := io.ReadFull(server, request); err != nil {
					return
				}
				var query wire.Msg
				if err := query.Unpack(request); err != nil || query.Response || len(query.Question) != 1 {
					return
				}
				select {
				case networkLookups <- struct{}{}:
				case <-ctx.Done():
					return
				}
				response := networkAnswer(&query, lookup)
				<-networkLookups
				if ctx.Err() != nil {
					return
				}
				packet, err := response.Pack()
				if err != nil || len(packet) > 65535 {
					return
				}
				binary.BigEndian.PutUint16(size[:], uint16(len(packet)))
				if _, err := server.Write(size[:]); err == nil {
					_, _ = server.Write(packet)
				}
			}()
			return client, nil
		},
	}
}

func networkAnswer(query *wire.Msg, lookup func(string) string) *wire.Msg {
	response := new(wire.Msg)
	response.SetReply(query)
	response.RecursionAvailable = true
	question := query.Question[0]
	if question.Qclass != wire.ClassINET || (question.Qtype != wire.TypeA && question.Qtype != wire.TypeAAAA) {
		response.Rcode = wire.RcodeNotImplemented
		return response
	}
	addresses := strings.Fields(lookup(strings.TrimSuffix(question.Name, ".")))
	valid := false
	seen := make(map[string]bool)
	for _, address := range addresses {
		ip := net.ParseIP(address)
		if ip == nil || seen[ip.String()] {
			continue
		}
		seen[ip.String()] = true
		valid = true
		header := wire.RR_Header{Name: question.Name, Rrtype: question.Qtype, Class: wire.ClassINET, Ttl: 60}
		if v4 := ip.To4(); v4 != nil && question.Qtype == wire.TypeA {
			response.Answer = append(response.Answer, &wire.A{Hdr: header, A: v4})
		} else if v4 == nil && question.Qtype == wire.TypeAAAA {
			response.Answer = append(response.Answer, &wire.AAAA{Hdr: header, AAAA: ip})
		}
	}
	if !valid {
		// An unavailable network or transient lookup failure is never NXDOMAIN.
		response.Rcode = wire.RcodeServerFailure
	}
	return response
}
