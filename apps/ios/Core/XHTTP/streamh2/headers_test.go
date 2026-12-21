package streamh2

import (
	"net/http"
	"reflect"
	"strings"
	"testing"

	"golang.org/x/net/http2/hpack"
)

func decodeRequestBlock(t *testing.T, req *http.Request) (http.Header, uint32) {
	t.Helper()
	block, n, err := encodeHeaders(req)
	if err != nil {
		t.Fatal(err)
	}
	if len(block) == 0 || block[0] != 0x20 || len(block) > 64<<10 {
		t.Fatal("missing HPACK reset or oversized block")
	}
	// Every block must be decodable by a fresh peer with its table disabled.
	fields, err := hpack.NewDecoder(0, nil).DecodeFull(block)
	if err != nil {
		t.Fatal(err)
	}
	got := make(http.Header)
	var size uint32
	for i, f := range fields {
		if strings.HasPrefix(f.Name, ":") != (i < 4) || strings.ToLower(f.Name) != f.Name {
			t.Fatalf("invalid field position or casing: %q", f.Name)
		}
		if (f.Name == "cookie" || f.Name == "authorization") && !f.Sensitive {
			t.Fatal("credential field allows indexing")
		}
		got[f.Name] = append(got[f.Name], f.Value)
		size += f.Size()
	}
	if size != n {
		t.Fatalf("reported list bytes %d, decoded %d", n, size)
	}
	return got, n
}

func TestEncodeHeadersXHTTP(t *testing.T) {
	req, err := http.NewRequest(http.MethodPost, "https://edge.invalid/one%2Ftwo/%D0%B0?q=%2B&pad=a+b#omit", http.NoBody)
	if err != nil {
		t.Fatal(err)
	}
	req.Host = "bücher.invalid:8443"
	req.Header = http.Header{
		"Host": {"ignored.invalid"}, "Content-Length": {"0"}, "Content-Type": {"application/grpc"},
		"Connection": {"keep-alive"}, "Proxy-Connection": {"close"}, "Keep-Alive": {"30"}, "Transfer-Encoding": {"chunked"},
		"TE": {"Trailers"}, "X-Pad": {"\tabc  ", "def"}, "User-Agent": {"custom", "ignored"},
		"Authorization": {"Bearer fixture"}, "Accept-Encoding": {"gzip, br"}, "Cookie": {"a=1; b=2", "c=3"},
	}
	want := http.Header{
		":authority": {"xn--bcher-kva.invalid:8443"}, ":method": {"POST"}, ":path": {"/one%2Ftwo/%D0%B0?q=%2B&pad=a+b"}, ":scheme": {"https"},
		"content-type": {"application/grpc"}, "te": {"trailers"}, "x-pad": {"abc", "def"}, "user-agent": {"custom"},
		"authorization": {"Bearer fixture"}, "accept-encoding": {"identity"}, "cookie": {"a=1", "b=2", "c=3"},
	}
	before := req.Header.Clone()
	for range 2 {
		got, _ := decodeRequestBlock(t, req)
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("invalid fields: %v", got)
		}
	}
	if !reflect.DeepEqual(before, req.Header) {
		t.Fatal("request mutated")
	}
}

func TestEncodeHeadersGETAndBudget(t *testing.T) {
	req, err := http.NewRequest("GET", "https://[::1]:443", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Host = ""
	got, _ := decodeRequestBlock(t, req)
	want := http.Header{":authority": {"[::1]:443"}, ":method": {"GET"}, ":path": {"/"}, ":scheme": {"https"}, "user-agent": {"Go-http-client/2.0"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("invalid GET headers: %v", got)
	}
	req.Header["User-Agent"] = nil
	req.Header.Set("X-Pad", "")
	got, n := decodeRequestBlock(t, req)
	if _, ok := got["user-agent"]; ok {
		t.Fatal("suppressed user-agent was emitted")
	}
	padding := strings.Repeat("x", 64<<10-int(n))
	req.Header.Set("X-Pad", padding)
	if _, n := decodeRequestBlock(t, req); n != 64<<10 {
		t.Fatalf("budget %d", n)
	}
	req.Header.Set("X-Pad", padding+"x")
	if b, n, err := encodeHeaders(req); err == nil || b != nil || n != 0 {
		t.Fatal("oversized decoded list accepted")
	}
}

func TestEncodeHeadersInvalid(t *testing.T) {
	for _, change := range []func(*http.Request){
		func(r *http.Request) { r.URL = nil },
		func(r *http.Request) { r.URL.Scheme = "file" },
		func(r *http.Request) { r.URL.RawQuery = "bad\r\nsecret" },
		func(r *http.Request) { r.URL.Opaque = "secret" },
		func(r *http.Request) { r.Host = "secret/host" },
		func(r *http.Request) { r.Method = "bad method" },
		func(r *http.Request) { r.Header[":path"] = []string{"/secret"} },
		func(r *http.Request) { r.Header["bad key"] = []string{"secret"} },
		func(r *http.Request) { r.Header.Set("Cookie", "secret\x00") },
		func(r *http.Request) { r.Header.Set("Content-Length", "0\r\nsecret") },
		func(r *http.Request) { r.Header.Set("TE", "gzip") },
		func(r *http.Request) { r.Header.Set("Upgrade", "websocket") },
		func(r *http.Request) { r.Header.Set("Connection", "x-extra") },
		func(r *http.Request) { r.Header.Set("Transfer-Encoding", "gzip") },
		func(r *http.Request) { r.Header.Set("Cookie", strings.Repeat("a=1;", 2000)) },
	} {
		req, err := http.NewRequest("POST", "https://edge.invalid/x", nil)
		if err != nil {
			t.Fatal(err)
		}
		change(req)
		if b, n, err := encodeHeaders(req); err == nil || b != nil || n != 0 || strings.Contains(err.Error(), "secret") {
			t.Fatalf("invalid request accepted or exposed: %v", err)
		}
	}
}
