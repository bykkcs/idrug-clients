package main

import (
	"errors"
	"golang.org/x/sys/windows"

	"idrug.local/profileworker/internal/worker"
	"os"
	"path/filepath"
	"unsafe"
)

// profileWorker is the unprivileged data-plane entry point used by Rust/Iced.
func profileWorker(config string) error {
	if !filepath.IsAbs(config) {
		return errors.New("profile path must be absolute")
	}
	self, e := os.Executable()
	if e != nil {
		return e
	}
	exe := filepath.Join(filepath.Dir(self), "xray.exe")
	t, e := windows.OpenCurrentProcessToken()
	if e != nil {
		return e
	}
	defer t.Close()
	var child *worker.Child
	if t.IsElevated() {
		var primary windows.Token
		if e = windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_DUPLICATE|windows.TOKEN_QUERY|windows.TOKEN_ASSIGN_PRIMARY, &primary); e != nil {
			return e
		}
		defer primary.Close()
		limited, err := userToken(primary)
		if err != nil {
			return err
		}
		defer limited.Close()
		// Explicitly remove privileges and cap integrity, even with UAC disabled.
		var low windows.Token
		owner, err := limited.GetTokenUser()
		if err != nil {
			return err
		}
		users, err := windows.CreateWellKnownSid(windows.WinBuiltinUsersSid)
		if err != nil {
			return err
		}
		world, err := windows.CreateWellKnownSid(windows.WinWorldSid)
		if err != nil {
			return err
		}
		restrict := []windows.SIDAndAttributes{{Sid: owner.User.Sid}, {Sid: users}, {Sid: world}}
		r, _, err := windows.NewLazySystemDLL("advapi32.dll").NewProc("CreateRestrictedToken").Call(uintptr(limited), 1, 0, 0, 0, 0, uintptr(len(restrict)), uintptr(unsafe.Pointer(&restrict[0])), uintptr(unsafe.Pointer(&low)))
		if r == 0 {
			return err
		}
		defer low.Close()
		medium, err := windows.StringToSid("S-1-16-8192")
		if err != nil {
			return err
		}
		label := windows.Tokenmandatorylabel{Label: windows.SIDAndAttributes{Sid: medium, Attributes: windows.SE_GROUP_INTEGRITY}}
		if err = windows.SetTokenInformation(low, windows.TokenIntegrityLevel, (*byte)(unsafe.Pointer(&label)), label.Size()); err != nil {
			return err
		}
		child, e = worker.Start(exe, config, pinnedXray, low)
	} else {
		child, e = worker.StartCurrent(exe, config, pinnedXray)
	}
	if e != nil {
		return e
	}
	defer child.Stop()
	return child.Wait()
}
