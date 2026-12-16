package worker

import (
	"errors"
	"golang.org/x/sys/windows"
	"unsafe"
)

// A SAFER-filtered primary token can retain TokenElevation on UAC-disabled
// Windows. Accept it only after checking its effective groups, integrity and
// complete privilege list, including disabled privileges it could re-enable.
func restrictedStandardToken(t windows.Token) bool {
	restricted, e := t.IsRestricted()
	if e != nil || !restricted {
		return false
	}
	groups, e := t.GetTokenGroups()
	if e != nil {
		return false
	}
	adminDenied := false
	medium := false
	for _, g := range groups.AllGroups() {
		if g.Sid.IsWellKnown(windows.WinBuiltinAdministratorsSid) {
			adminDenied = g.Attributes&windows.SE_GROUP_USE_FOR_DENY_ONLY != 0 && g.Attributes&windows.SE_GROUP_ENABLED == 0
		}
		if g.Attributes&windows.SE_GROUP_INTEGRITY != 0 {
			medium = g.Sid.String() == "S-1-16-8192" || g.Sid.String() == "S-1-16-4096"
		}
	}
	if !adminDenied || !medium {
		return false
	}
	var size uint32
	e = windows.GetTokenInformation(t, windows.TokenPrivileges, nil, 0, &size)
	if !errors.Is(e, windows.ERROR_INSUFFICIENT_BUFFER) || size < 4 || size > 65536 {
		return false
	}
	data := make([]byte, size)
	if windows.GetTokenInformation(t, windows.TokenPrivileges, &data[0], size, &size) != nil {
		return false
	}
	privs := (*windows.Tokenprivileges)(unsafe.Pointer(&data[0]))
	var traverse windows.LUID
	name, _ := windows.UTF16PtrFromString("SeChangeNotifyPrivilege")
	if windows.LookupPrivilegeValue(nil, name, &traverse) != nil {
		return false
	}
	for _, p := range privs.AllPrivileges() {
		if p.Luid != traverse {
			return false
		}
	}
	return true
}
