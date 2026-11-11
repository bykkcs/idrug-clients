package main

import (
	"errors"
	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
)

// Protect before Open returns: Device starts receive/send routines afterwards.
type protectedBind struct {
	*conn.StdNetBind
	protect func(int) bool
}

func newProtectedBind(protect func(int) bool) *protectedBind {
	return &protectedBind{StdNetBind: conn.NewStdNetBind().(*conn.StdNetBind), protect: protect}
}

func (b *protectedBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, actual, err := b.StdNetBind.Open(port)
	if err != nil {
		return nil, 0, err
	}
	protected := 0
	for _, peek := range []func() (int, error){b.PeekLookAtSocketFd4, b.PeekLookAtSocketFd6} {
		fd, err := peek()
		if err != nil || fd < 0 {
			continue
		}
		if b.protect == nil || !b.protect(fd) {
			b.StdNetBind.Close()
			return nil, 0, errors.New("Android rejected AWG socket protection")
		}
		protected++
	}
	if protected == 0 {
		b.StdNetBind.Close()
		return nil, 0, errors.New("AWG bind has no protected socket")
	}
	return fns, actual, nil
}
