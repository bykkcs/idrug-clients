package main

import (
	"bytes"
	"context"
	"io"
	"net"
	"strconv"
	"sync"
	"time"
)

// SOCKS5 UDP associations die with their TCP control connection. Datagram
// senders are pinned to one loopback endpoint; no remote/open relay is exposed.
func serveUDP(parent context.Context, control net.Conn, requested string, dialer tunnelDialer) {
	host, portText, err := net.SplitHostPort(requested)
	if err != nil {
		return
	}
	ip := net.ParseIP(host)
	if ip == nil || (!ip.IsUnspecified() && !ip.IsLoopback()) {
		_ = replySOCKS(control, 2, "127.0.0.1:0")
		return
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		return
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return
	}
	defer udp.Close()
	if replySOCKS(control, 0, udp.LocalAddr().String()) != nil {
		return
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	stop := context.AfterFunc(ctx, func() { _ = udp.Close(); _ = control.Close() })
	defer stop()
	go func() { _, _ = io.Copy(io.Discard, control); cancel() }()
	var readers sync.WaitGroup
	flows := map[string]net.Conn{}
	var flowMu sync.Mutex
	defer func() {
		cancel()
		flowMu.Lock()
		for _, flow := range flows {
			_ = flow.Close()
		}
		flowMu.Unlock()
		readers.Wait()
	}()
	var sender *net.UDPAddr
	packet := make([]byte, 65535)
	_ = udp.SetReadDeadline(time.Now().Add(60 * time.Second))
	for {
		n, source, e := udp.ReadFromUDP(packet)
		if e != nil {
			return
		}
		if !source.IP.IsLoopback() || (port != 0 && source.Port != port) {
			continue
		}
		if sender != nil && sender.String() != source.String() {
			continue
		}
		if n < 4 || packet[0] != 0 || packet[1] != 0 || packet[2] != 0 {
			continue
		}
		body := bytes.NewReader(packet[3:n])
		destination, e := readSOCKSAddress(body)
		if e != nil {
			continue
		}
		// Invalid datagrams cannot claim an association or keep it alive.
		_, destinationPort, err := net.SplitHostPort(destination)
		if err != nil || destinationPort == "0" {
			continue
		}
		if sender == nil {
			sender = source
		}
		_ = udp.SetReadDeadline(time.Now().Add(60 * time.Second))
		payload := packet[n-body.Len() : n]
		flowMu.Lock()
		remote := flows[destination]
		full := len(flows) >= 128
		flowMu.Unlock()
		if remote == nil {
			if full {
				continue
			}
			dialCtx, end := context.WithTimeout(ctx, 3*time.Second)
			remote, e = dialer.DialContext(dialCtx, "udp", destination)
			end()
			if e != nil {
				continue
			}
			flowMu.Lock()
			flows[destination] = remote
			flowMu.Unlock()
			readers.Add(1)
			go func(remote net.Conn, destination string, target *net.UDPAddr) {
				defer readers.Done()
				defer remote.Close()
				defer func() {
					flowMu.Lock()
					if flows[destination] == remote {
						delete(flows, destination)
					}
					flowMu.Unlock()
				}()
				address, _ := socksAddress(destination)
				header := append([]byte{0, 0, 0}, address...)
				buffer := make([]byte, 65507-len(header))
				for {
					_ = remote.SetReadDeadline(time.Now().Add(60 * time.Second))
					count, e := remote.Read(buffer)
					if e != nil {
						return
					}
					reply := append(append([]byte{}, header...), buffer[:count]...)
					if _, e = udp.WriteToUDP(reply, target); e != nil {
						return
					}
					_ = udp.SetReadDeadline(time.Now().Add(60 * time.Second))
				}
			}(remote, destination, sender)
		}
		_ = remote.SetWriteDeadline(time.Now().Add(3 * time.Second))
		if _, e = remote.Write(payload); e != nil {
			_ = remote.Close()
		}
	}
}
