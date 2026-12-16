// Package worker owns a Windows data-plane process and its kill-on-close job.
package worker

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"golang.org/x/sys/windows"
	"io"
	"os"
	"path/filepath"
	"unsafe"
)

// The pinned Xray release maps configuration errors to exit 23 in main/run.go.
// Preserve only that category across the process boundary, never log its output.
var ErrInvalidConfig = errors.New("Xray rejected the configuration")

type Child struct{ job, process windows.Handle }

// Start takes only broker-owned absolute paths. The caller supplies the token of
// the non-elevated worker, never the service's effective token.
func Start(exe, config, expectedHash string, token windows.Token) (*Child, error) {
	return start(exe, config, expectedHash, token, false)
}

// StartCurrent inherits the verified non-elevated caller token and needs no
// service privileges. Elevated callers must supply a filtered token.
func StartCurrent(exe, config, expectedHash string) (*Child, error) {
	t, e := windows.OpenCurrentProcessToken()
	if e != nil {
		return nil, e
	}
	defer t.Close()
	return start(exe, config, expectedHash, t, true)
}
func start(exe, config, expectedHash string, token windows.Token, inheritIdentity bool) (*Child, error) {
	if token == 0 || !filepath.IsAbs(exe) || !filepath.IsAbs(config) {
		return nil, errors.New("invalid worker identity or path")
	}
	var elevated, returned uint32
	if err := windows.GetTokenInformation(token, windows.TokenElevation, (*byte)(unsafe.Pointer(&elevated)), 4, &returned); err != nil || returned != 4 || (elevated != 0 && (inheritIdentity || !restrictedStandardToken(token))) {
		return nil, errors.New("verified non-elevated worker token required")
	}
	user, e := token.GetTokenUser()
	if e != nil {
		return nil, e
	}
	if user.User.Sid.IsWellKnown(windows.WinLocalSystemSid) {
		return nil, errors.New("SYSTEM worker denied")
	}
	app, e := windows.UTF16PtrFromString(exe)
	if e != nil {
		return nil, e
	}
	// Share only reads until CreateProcess has mapped the verified executable.
	fh, e := windows.CreateFile(app, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if e != nil {
		return nil, e
	}
	f := os.NewFile(uintptr(fh), exe)
	defer f.Close()
	hash := sha256.New()
	if _, e = io.Copy(hash, f); e != nil {
		return nil, e
	}
	if fmt.Sprintf("%x", hash.Sum(nil)) != expectedHash {
		return nil, errors.New("runtime digest mismatch")
	}
	job, e := windows.CreateJobObject(nil, nil)
	if e != nil {
		return nil, e
	}
	keep := false
	defer func() {
		if !keep {
			windows.CloseHandle(job)
		}
	}()
	var lim windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	lim.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | windows.JOB_OBJECT_LIMIT_ACTIVE_PROCESS
	lim.BasicLimitInformation.ActiveProcessLimit = 1
	if _, e = windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation, uintptr(unsafe.Pointer(&lim)), uint32(unsafe.Sizeof(lim))); e != nil {
		return nil, e
	}
	cmd, e := windows.UTF16PtrFromString(windows.ComposeCommandLine([]string{exe, "run", "-config", config}))
	if e != nil {
		return nil, e
	}
	dir, e := windows.UTF16PtrFromString(filepath.Dir(exe))
	if e != nil {
		return nil, e
	}
	root, e := windows.GetSystemWindowsDirectory()
	if e != nil {
		return nil, e
	}
	env, e := windows.UTF16FromString("SystemRoot=" + root)
	if e != nil {
		return nil, e
	}
	env = append(env, 0)
	attrs, e := windows.NewProcThreadAttributeList(1)
	if e != nil {
		return nil, e
	}
	defer attrs.Delete()
	// PROC_THREAD_ATTRIBUTE_JOB_LIST binds containment at process creation.
	const jobList = 0x0002000D
	if e = attrs.Update(jobList, unsafe.Pointer(&job), unsafe.Sizeof(job)); e != nil {
		return nil, e
	}
	si := windows.StartupInfoEx{ProcThreadAttributeList: attrs.List()}
	si.Cb = uint32(unsafe.Sizeof(si))
	var pi windows.ProcessInformation
	if inheritIdentity {
		e = windows.CreateProcess(app, cmd, nil, nil, false, windows.EXTENDED_STARTUPINFO_PRESENT|windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, &env[0], dir, &si.StartupInfo, &pi)
	} else {
		e = windows.CreateProcessAsUser(token, app, cmd, nil, nil, false, windows.EXTENDED_STARTUPINFO_PRESENT|windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, &env[0], dir, &si.StartupInfo, &pi)
	}
	if errors.Is(e, windows.ERROR_PRIVILEGE_NOT_HELD) && !inheritIdentity {
		// Secondary Logon accepts STARTUPINFO. Keep the process suspended until
		// its job owns it, and terminate on any containment failure.
		basic := windows.StartupInfo{}
		basic.Cb = uint32(unsafe.Sizeof(basic))
		r, _, err := windows.NewLazySystemDLL("advapi32.dll").NewProc("CreateProcessWithTokenW").Call(uintptr(token), 0, uintptr(unsafe.Pointer(app)), uintptr(unsafe.Pointer(cmd)), windows.CREATE_SUSPENDED|windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, uintptr(unsafe.Pointer(&env[0])), uintptr(unsafe.Pointer(dir)), uintptr(unsafe.Pointer(&basic)), uintptr(unsafe.Pointer(&pi)))
		if r == 0 {
			e = err
		} else {
			e = windows.AssignProcessToJobObject(job, pi.Process)
			if e == nil {
				_, e = windows.ResumeThread(pi.Thread)
			}
			if e != nil {
				windows.TerminateProcess(pi.Process, 1)
				windows.CloseHandle(pi.Thread)
				windows.CloseHandle(pi.Process)
			}
		}
	}
	if e != nil {
		return nil, e
	}
	defer windows.CloseHandle(pi.Thread)
	keep = true
	return &Child{job, pi.Process}, nil
}
func (c *Child) Stop() error {
	if err := windows.CloseHandle(c.job); err != nil {
		return err
	}
	defer windows.CloseHandle(c.process)
	state, e := windows.WaitForSingleObject(c.process, 5000)
	if e != nil {
		return e
	}
	if state != windows.WAIT_OBJECT_0 {
		return errors.New("worker shutdown timeout")
	}
	return nil
}

// Wait blocks until the child stops. The outer Rust job owns the broker's lifetime.
func (c *Child) Wait() error {
	state, e := windows.WaitForSingleObject(c.process, windows.INFINITE)
	if e != nil {
		return e
	}
	if state != windows.WAIT_OBJECT_0 {
		return errors.New("worker wait failed")
	}
	var code uint32
	if e = windows.GetExitCodeProcess(c.process, &code); e != nil {
		return e
	}
	if code == 23 {
		return ErrInvalidConfig
	}
	if code != 0 {
		return errors.New("Xray exited with an error")
	}
	return nil
}
