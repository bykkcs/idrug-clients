package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
)

func association(c net.Conn) {
	defer c.Close()
	hdr := make([]byte, 3)
	if _, err := io.ReadFull(c, hdr); err != nil || !bytes.Equal(hdr, []byte{5, 1, 0}) {
		return
	}
	c.Write([]byte{5, 0})
	req := make([]byte, 10)
	if _, err := io.ReadFull(c, req); err != nil || req[1] != 3 || req[3] != 1 {
		return
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return
	}
	defer udp.Close()
	port := uint16(udp.LocalAddr().(*net.UDPAddr).Port)
	c.Write([]byte{5, 0, 0, 1, 127, 0, 0, 1, byte(port >> 8), byte(port)})
	go func() { io.Copy(io.Discard, c); udp.Close() }()
	b := make([]byte, 256)
	for {
		n, peer, err := udp.ReadFromUDP(b)
		if err != nil {
			return
		}
		if n != 16 || !bytes.Equal(b[:10], []byte{0, 0, 0, 1, 192, 0, 2, 1, 74, 56}) || string(b[10:14]) != "GAME" {
			continue
		}
		if seq := binary.BigEndian.Uint16(b[14:16]); len(os.Args) == 3 && os.Args[2] == "silence" && seq >= 10 && seq < 18 {
			continue
		}
		binary.BigEndian.PutUint16(b[n:], port)
		udp.WriteToUDP(b[:n+2], peer)
	}
}
func main() {
	ln, err := net.Listen("tcp4", "127.0.0.1:"+os.Args[1])
	if err != nil {
		panic(err)
	}
	fmt.Println("ready")
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go association(c)
	}
}
