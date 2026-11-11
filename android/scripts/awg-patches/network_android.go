//go:build android

package main

// int idrug_awg_protect_fd(int fd);
import "C"

func androidProtectedBind() *protectedBind {
	return newProtectedBind(func(fd int) bool { return C.idrug_awg_protect_fd(C.int(fd)) != 0 })
}

//export awgRefreshNetwork
func awgRefreshNetwork(tunnelHandle int32, endpoints string) int32 {
	tunnelHandlesMu.RLock()
	defer tunnelHandlesMu.RUnlock()
	handle, ok := tunnelHandles[tunnelHandle]
	if !ok {
		return -1
	}
	if err := refreshDeviceNetwork(handle.device, endpoints); err != nil {
		return -2
	}
	return 0
}
