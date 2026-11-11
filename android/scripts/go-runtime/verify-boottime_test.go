package main

import (
	"encoding/binary"
	"testing"
)

func TestClockInstructions(t *testing.T) {
	for _, test := range []struct {
		word uint32
		want int
	}{
		{0x320003e0, 1}, {0x52800020, 1}, {0x32000be0, 7}, {0x528000e0, 7},
	} {
		code := make([]byte, 4)
		binary.LittleEndian.PutUint32(code, test.word)
		got, err := clockID(code)
		if err != nil || got != test.want {
			t.Fatalf("instruction %#x: got %d, %v", test.word, got, err)
		}
	}
}

func TestUnknownOrAmbiguousClockIsRejected(t *testing.T) {
	for _, words := range [][]uint32{{0xd65f03c0}, {0x320003e0, 0x32000be0}} {
		code := make([]byte, len(words)*4)
		for i, word := range words {
			binary.LittleEndian.PutUint32(code[i*4:], word)
		}
		if _, err := clockID(code); err == nil {
			t.Fatal("unverified clock accepted")
		}
	}
}
