package main

import (
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"strconv"
	"time"
)

func main() {
	a := os.Args[1]
	if a == "echo" {
		c, e := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if e != nil {
			panic(e)
		}
		fmt.Println(c.LocalAddr().(*net.UDPAddr).Port)
		b := make([]byte, 128)
		for {
			n, r, e := c.ReadFromUDP(b)
			if e != nil {
				return
			}
			if n == 6 && string(b[:4]) == "GAME" {
				binary.BigEndian.PutUint16(b[6:], uint16(r.Port))
				c.WriteToUDP(b[:8], r)
			}
		}
	}
	dst := "192.0.2.1:19000"
	if a == "direct" {
		dst = "1.1.1.1:53"
	}
	r, _ := net.ResolveUDPAddr("udp4", dst)
	c, e := net.DialUDP("udp4", nil, r)
	if e != nil {
		panic(e)
	}
	defer c.Close()
	fmt.Println("socket", c.LocalAddr())
	b := make([]byte, 2048)
	for i := 1; i <= 55; i++ {
		p := []byte{'G', 'A', 'M', 'E', 0, 0}
		if a == "direct" {
			p = []byte{0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 5, 'i', 'd', 'r', 'u', 'g', 2, 'p', 'w', 0, 0, 1, 0, 1}
			binary.BigEndian.PutUint16(p, uint16(i))
		} else {
			binary.BigEndian.PutUint16(p[4:], uint16(i))
		}
		t := time.Now()
		c.Write(p)
		c.SetReadDeadline(t.Add(360 * time.Millisecond))
		res := "loss"
		for {
			n, e := c.Read(b)
			if e != nil {
				break
			}
			if a == "direct" && n > 12 && int(binary.BigEndian.Uint16(b)) == i && b[2]&128 != 0 && b[3]&15 == 0 && binary.BigEndian.Uint16(b[6:]) > 0 {
				res = "ok"
				break
			}
			if a != "direct" && n == 8 && string(b[:6]) == string(p) {
				res = "ok:" + strconv.Itoa(int(binary.BigEndian.Uint16(b[6:])))
				break
			}
		}
		fmt.Println(t.UnixMilli(), i, res)
		time.Sleep(time.Until(t.Add(500 * time.Millisecond)))
	}
}
