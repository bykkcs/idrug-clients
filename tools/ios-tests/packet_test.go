package tun_test

import (
    "bytes"
    "encoding/binary"
    "fmt"
    "net"
    "testing"
    "time"

    "github.com/xtls/xray-core/core"
    _ "github.com/xtls/xray-core/main/distro/all"
    "github.com/xtls/xray-core/proxy/tun"
)

func TestMobileUDP(t *testing.T) {
    server, err := net.ListenPacket("udp4", "127.0.0.1:0")
    if err != nil { t.Fatal(err) }
    defer server.Close()
    go func() {
        var b [2048]byte
        for {
            n, peer, err := server.ReadFrom(b[:])
            if err != nil { return }
            if _, err := server.WriteTo(b[:n], peer); err != nil { return }
        }
    }()
    cfg := fmt.Sprintf(`{"inbounds":[{"protocol":"tun","settings":{"name":"packetFlow","mtu":1400}}],"outbounds":[{"protocol":"freedom","settings":{"redirect":"%s"}}]}`, server.LocalAddr())
    for i := 0; i < 2; i++ {
        func() {
            x, err := core.StartInstance("json", []byte(cfg))
            if err != nil { t.Fatal(err) }
            defer x.Close()
            port := tun.Active.Load()
            if port == nil { t.Fatal("No packet port") }
            defer port.Close()
            packet := []byte{69,0,0,32,0,0,0,0,64,17,0,0,198,18,0,1,192,0,2,1,128,1,20,20,0,12,0,0,97,98,99,byte(i)}
            var sum uint32
            for n:=0; n<20; n+=2 { sum += uint32(binary.BigEndian.Uint16(packet[n:])) }
            binary.BigEndian.PutUint16(packet[10:], ^uint16(sum>>16 + sum&65535))
            port.In <- packet
            select {
            case reply := <-port.Out:
                if len(reply)!=32 || !bytes.Equal(reply[28:],packet[28:]) || !bytes.Equal(reply[16:20],packet[12:16]) || !bytes.Equal(reply[22:24],packet[20:22]) { t.Fatalf("unexpected UDP reply %x",reply) }
            case <-time.After(5*time.Second):
                t.Fatal("No UDP echo")
            }
        }()
    }
}
