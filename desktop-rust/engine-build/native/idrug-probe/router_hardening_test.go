package main

import (
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func TestAnonymousClientsCannotHoldAWGRouterSlots(t *testing.T) {
	auth := routerConfig{Username: strings.Repeat("u", 32), Password: strings.Repeat("p", 64)}
	address, _ := encryptedRouterFixture(t, auth)
	for i := 0; i < 140; i++ {
		c, err := net.Dial("tcp4", address)
		if err != nil {
			t.Fatal(err)
		}
		_ = c.SetDeadline(time.Now().Add(time.Second))
		_, _ = c.Write([]byte{5, 1, 0})
		var reply [2]byte
		_, err = io.ReadFull(c, reply[:])
		c.Close()
		if err != nil || reply != [2]byte{5, 255} {
			t.Fatalf("anonymous client accepted: %v %v", reply, err)
		}
	}
	c, _ := socksClient(t, address, 1, "10.97.0.1:8080", auth)
	_, _ = c.Write([]byte("ok"))
	var reply [2]byte
	if _, err := io.ReadFull(c, reply[:]); err != nil || string(reply[:]) != "ok" {
		t.Fatalf("authenticated client failed: %v", err)
	}
}

func TestMalformedUDPDoesNotClaimAuthenticatedAssociation(t *testing.T) {
	auth := routerConfig{Username: strings.Repeat("u", 32), Password: strings.Repeat("p", 64)}
	address, _ := encryptedRouterFixture(t, auth)
	_, bound := socksClient(t, address, 3, "127.0.0.1:0", auth)
	relay, err := net.ResolveUDPAddr("udp4", bound)
	if err != nil {
		t.Fatal(err)
	}
	attacker, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer attacker.Close()
	victim, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer victim.Close()
	_, _ = attacker.WriteToUDP([]byte{255}, relay)
	time.Sleep(20 * time.Millisecond)
	dst, _ := socksAddress("10.97.0.1:8080")
	packet := append(append([]byte{0, 0, 0}, dst...), []byte("valid")...)
	_, _ = victim.WriteToUDP(packet, relay)
	_ = victim.SetReadDeadline(time.Now().Add(3 * time.Second))
	buffer := make([]byte, 1024)
	n, _, err := victim.ReadFromUDP(buffer)
	if err != nil || string(buffer[3+len(dst):n]) != "valid" {
		t.Fatalf("legitimate datagram blocked: %v", err)
	}
}

func TestHealthSlotSurvivesFullDataLane(t *testing.T) {
	auth := routerConfig{Username: strings.Repeat("u", 32), Password: strings.Repeat("p", 64)}
	address, _ := encryptedRouterFixture(t, auth)
	for i := 0; i < 128; i++ {
		socksClient(t, address, 3, "127.0.0.1:0", auth)
	}
	health := auth
	health.Username += "-health"
	c, _ := socksClient(t, address, 1, "10.97.0.1:8080", health)
	_, _ = c.Write([]byte("health"))
	reply := make([]byte, 6)
	if _, err := io.ReadFull(c, reply); err != nil || string(reply) != "health" {
		t.Fatalf("reserved health slot failed: %v", err)
	}
}
