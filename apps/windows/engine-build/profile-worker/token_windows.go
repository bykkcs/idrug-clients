package main

import (
	"golang.org/x/sys/windows"
	"unsafe"
)

// If UAC did not issue a linked token, Windows SAFER can derive a normal-user
// token from the enrolled session. worker.Start independently checks elevation.
func userToken(t windows.Token) (windows.Token, error) {
	limited, e := t.GetLinkedToken()
	if e == nil {
		return limited, nil
	}
	api := windows.NewLazySystemDLL("advapi32.dll")
	var level windows.Handle
	r, _, e := api.NewProc("SaferCreateLevel").Call(1, 0x20000, 1, uintptr(unsafe.Pointer(&level)), 0)
	if r == 0 {
		return 0, e
	}
	defer api.NewProc("SaferCloseLevel").Call(uintptr(level))
	r, _, e = api.NewProc("SaferComputeTokenFromLevel").Call(uintptr(level), uintptr(t), uintptr(unsafe.Pointer(&limited)), 0, 0)
	if r == 0 {
		return 0, e
	}
	return limited, nil
}
