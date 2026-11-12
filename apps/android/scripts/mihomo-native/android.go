package main

/*
#include <stdlib.h>
int idrug_protect_socket(int fd);
void idrug_log_message(const char *message);
*/
import "C"
import (
	logrus "github.com/sirupsen/logrus"
	"unsafe"
)

type androidLogWriter struct{}

func (androidLogWriter) Write(message []byte) (int, error) {
	length := len(message)
	if len(message) > 4096 {
		message = message[:4096]
	}
	raw := C.CString(string(message))
	C.idrug_log_message(raw)
	C.free(unsafe.Pointer(raw))
	return length, nil
}
func init() { logrus.SetOutput(androidLogWriter{}) }

type androidController struct{}

func (androidController) ProtectFd(fd int) bool { return C.idrug_protect_socket(C.int(fd)) != 0 }
func cError(err error) *C.char {
	if err == nil {
		return nil
	}
	return C.CString(err.Error())
}

//export idrug_start
func idrug_start(raw, home *C.char) *C.char {
	return cError(Start(C.GoString(raw), C.GoString(home), androidController{}))
}

//export idrug_stop
func idrug_stop() *C.char { return cError(Stop()) }

//export idrug_validate
func idrug_validate(raw *C.char) *C.char { return cError(Validate(C.GoString(raw))) }

//export idrug_downloaded
func idrug_downloaded() C.longlong { return C.longlong(Downloaded()) }

//export idrug_uploaded
func idrug_uploaded() C.longlong { return C.longlong(Uploaded()) }

//export idrug_probe
func idrug_probe(raw, roots *C.char) C.longlong {
	return C.longlong(Probe(C.GoString(raw), C.GoString(roots)))
}

//export idrug_physical_network
func idrug_physical_network(available C.int) { PhysicalNetworkAvailable(available != 0) }

//export idrug_pause_network
func idrug_pause_network() *C.char { return cError(PauseNetwork()) }

//export idrug_resume_network
func idrug_resume_network() *C.char { return cError(ResumeNetwork()) }
